from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = Path(os.environ.get("IELTS_CLI_BIN") or (REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"))
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

RESILIENCE_BROWSER_HARNESS = r"""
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

function parseAttrs(attrsRaw) {
  const attrs = {};
  const attrRegex = /([a-zA-Z0-9_-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let am;
  while ((am = attrRegex.exec(attrsRaw || "")) !== null) {
    const key = am[1].toLowerCase();
    const val = am[2] !== undefined ? am[2] : am[3] !== undefined ? am[3] : am[4] !== undefined ? am[4] : "";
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
    const attrRegex = /\[([a-zA-Z0-9_-]+)(?:(\*|\^)?=["']([^"']*)["'])?\]/g;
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
  const tokenRegex = /<(\/?)(h1|h2|h3|div|section|article|span|p|li|header|main|textarea|img|audio|source)\b([^>]*?)(\/?)>/gi;
  const nodes = [];
  const stack = [];
  const voidTags = new Set(["IMG", "SOURCE"]);
  let match;
  while ((match = tokenRegex.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    const isSelfClosing = match[4] === "/" || voidTags.has(tagName);
    if (!isClosing) {
      const { attrs, dataset } = parseAttrs(match[3] || "");
      const parent = stack.length > 0 ? stack[stack.length - 1].node : null;
      const node = {
        nodeType: 1,
        tagName,
        className: attrs["class"] || "",
        id: attrs["id"] || "",
        src: attrs["src"] || "",
        alt: attrs["alt"] || "",
        type: attrs["type"] || "",
        parentElement: parent,
        parentNode: parent,
        innerHTML: "",
        innerText: "",
        textContent: "",
        value: "",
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
      };
      if (attrs["style"]) {
        const s = attrs["style"].toLowerCase();
        if (s.includes("display:none") || s.includes("display: none")) node.style.display = "none";
        if (s.includes("visibility:hidden") || s.includes("visibility: hidden")) node.style.visibility = "hidden";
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
          const text = stripTags(innerHtml);
          frame.node.innerHTML = innerHtml;
          frame.node.innerText = text;
          frame.node.textContent = text;
          frame.node.value = tagName === "TEXTAREA" ? text : "";
          break;
        }
      }
    }
  }
  return nodes;
}

let currentHtml = config.html || "<html><head><title></title></head><body></body></html>";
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
  readyState: config.initialReadyState || "complete",
  documentElement,
  body: config.initialBodyNull ? null : bodyElement,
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
  const bodyHtml = bodyMatch ? bodyMatch[1] : currentHtml;
  const bodyText = stripTags(bodyHtml);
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
    if (url !== undefined && url !== null) updateLocation(url);
  }
  replaceState(state, title, url) {
    this.state = state;
    if (url !== undefined && url !== null) updateLocation(url);
  }
}
const historyObj = new History();

const startMs = 1700000000000;
let nowMs = startMs;
let nextTimerId = 1;
const activeTimers = new Map();
const timeoutDelays = [];
const intervalDelays = [];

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

function hostFetch(input, init) {
  transportStats.fetchCalls += 1;
  const rawUrl = typeof input === "string" ? input : input && input.url ? input.url : String(input);
  const absUrl = new URL(rawUrl, locationObj.href).href;
  const spec = dequeueResponse(absUrl);
  if (!spec) {
    const notFound = new Response("Not Found", { status: 404, headers: { "content-type": "text/plain" } });
    Object.defineProperty(notFound, "url", { value: absUrl });
    return Promise.resolve(notFound);
  }
  const contentType = spec.contentType || "application/json";
  const bodyTextOut =
    typeof spec.responseBody === "string"
      ? spec.responseBody
      : JSON.stringify(spec.responseBody !== undefined ? spec.responseBody : {});
  const resp = new Response(bodyTextOut, { status: spec.status || 200, headers: { "content-type": contentType } });
  Object.defineProperty(resp, "url", { value: absUrl });
  return Promise.resolve(resp);
}

const autoCaptureMessages = [];
const autoCaptureFailureMessages = [];
const mediaDiscoveredMessages = [];
let failNextCapturePostMessage = false;
const webkitObj = {
  messageHandlers: {
    ieltsWorkbenchAutoCapture: {
      postMessage(msg) {
        let decoded = msg;
        if (typeof msg === "string") {
          try { decoded = JSON.parse(msg); } catch (_) {}
        } else if (msg && typeof msg === "object") {
          decoded = JSON.parse(JSON.stringify(msg));
        }
        const isFailureEvent = Boolean(
          decoded && typeof decoded === "object" && decoded.event === "autoCaptureFailed"
        );
        if (!isFailureEvent && failNextCapturePostMessage) {
          throw new Error("simulated WebKit IPC failure");
        }
        const record = { atMs: nowMs - startMs, message: decoded };
        autoCaptureMessages.push(record);
        if (isFailureEvent) {
          autoCaptureFailureMessages.push(record);
        }
      },
    },
    ...(config.enableMediaHandler
      ? {
          ieltsWorkbenchMediaDiscovered: {
            postMessage(msg) {
              let decoded = msg;
              if (typeof msg === "string") {
                try { decoded = JSON.parse(msg); } catch (_) {}
              }
              mediaDiscoveredMessages.push({ atMs: nowMs - startMs, message: decoded });
            },
          },
        }
      : {}),
  },
};

// Mock Audio constructor for passive HTMLMediaElement / Audio() observation test
const audioCtorCalls = [];
function MockAudio(src) {
  audioCtorCalls.push({
    argCount: arguments.length,
    hadUndefinedArg: arguments.length > 0 && src === undefined,
    src: arguments.length > 0 ? String(src) : "",
  });
  this.src = arguments.length > 0 ? String(src) : "";
}
globalThis.Audio = MockAudio;

const mockObservers = [];
if (config.enableMutationObserver) {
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

globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.location = locationObj;
globalThis.document = documentObj;
if (config.nextData !== undefined) globalThis.__NEXT_DATA__ = config.nextData;
globalThis.History = History;
globalThis.history = historyObj;
globalThis.fetch = hostFetch;
globalThis.webkit = webkitObj;
globalThis.Date = VirtualDate;
globalThis.setTimeout = virtualSetTimeout;
globalThis.clearTimeout = virtualClearTimeout;
globalThis.setInterval = virtualSetInterval;
globalThis.clearInterval = virtualClearInterval;
globalThis.addEventListener = (type, fn) => addListener(windowListeners, type, fn);
globalThis.removeEventListener = (type, fn) => removeListener(windowListeners, type, fn);
globalThis.dispatchEvent = (evt) => emitEvent(windowListeners, globalThis, evt.type, evt);

const bridgeSource = fs.readFileSync(bridgePath, "utf8");
vm.runInThisContext(bridgeSource, { filename: bridgePath });

async function run() {
  const checkpoints = {};
  const captures = {};
  const actions = config.actions || [];
  await flushMicrotasks();

  for (const action of actions) {
    if (action.type === "advance") {
      await advanceClock(action.ms);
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
        await resp.text();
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
        await resp.text();
      }
      await flushMicrotasks();
    } else if (action.type === "pushState") {
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      window.history.pushState(action.state || {}, "", action.url);
      await flushMicrotasks();
    } else if (action.type === "domContentLoaded") {
      if (action.mountBody) {
        documentObj.body = bodyElement;
      }
      documentObj.readyState = "interactive";
      documentObj.dispatchEvent({ type: "DOMContentLoaded" });
      await flushMicrotasks();
    } else if (action.type === "mountBody") {
      documentObj.body = bodyElement;
    } else if (action.type === "injectHostileHeadingNode") {
      const msg = String(action.message || "hostile DOM node");
      const hostile = {
        nodeType: 1,
        tagName: "H1",
        id: "hostile-heading",
        parentElement: bodyElement,
        parentNode: bodyElement,
        get className() { throw new Error(msg); },
        get style() { throw new Error(msg); },
        getAttribute() { throw new Error(msg); },
        get textContent() { throw new Error(msg); },
        get innerText() { throw new Error(msg); },
      };
      allNodes.unshift(hostile);
    } else if (action.type === "failNextSetTimeout") {
      failNextSetTimeoutError = String(action.message || "simulated timer error");
    } else if (action.type === "setFailCapturePostMessage") {
      failNextCapturePostMessage = Boolean(action.enabled);
    } else if (action.type === "bypassPushState") {
      if (action.html !== undefined) applyHtml(action.html, action.pageTitle);
      updateLocation(action.url);
      await flushMicrotasks();
    } else if (action.type === "syncRouteFromHost") {
      window.__ieltsWorkbenchBridge.syncRouteFromHost(action.url);
      await flushMicrotasks();
    } else if (action.type === "notifyAutoCaptureResult") {
      window.__ieltsWorkbenchBridge.notifyAutoCaptureResult(action.fingerprint, action.status);
    } else if (action.type === "resetFingerprint") {
      window.__ieltsWorkbenchBridge.resetFingerprint(action.fingerprint);
    } else if (action.type === "retryAutoCapture") {
      window.__ieltsWorkbenchBridge.retryAutoCapture();
      await flushMicrotasks();
    } else if (action.type === "setHtml") {
      applyHtml(action.html || "", action.pageTitle);
      await flushMicrotasks();
    } else if (action.type === "emitMutation") {
      const added = allNodes.map((n) => {
        if (n && n.nodeType === undefined) n.nodeType = 1;
        return n;
      });
      for (const obs of mockObservers) {
        if (obs._connected && typeof obs._cb === "function") {
          obs._cb([{ type: "childList", target: bodyElement, addedNodes: added, removedNodes: [] }], obs);
        }
      }
      await flushMicrotasks();
    } else if (action.type === "pruneMemoryCaches") {
      if (window.__ieltsWorkbenchBridge && typeof window.__ieltsWorkbenchBridge.pruneMemoryCaches === "function") {
        window.__ieltsWorkbenchBridge.pruneMemoryCaches();
      }
      await flushMicrotasks();
    } else if (action.type === "newAudio") {
      new window.Audio(action.url);
    } else if (action.type === "newAudioNoArg") {
      new window.Audio();
    } else if (action.type === "manualCapture") {
      captures[action.name] = window.__ieltsWorkbenchBridge.capture();
    } else if (action.type === "checkpoint") {
      const captureCount = autoCaptureMessages.filter(
        (m) => !(m.message && typeof m.message === "object" && m.message.event === "autoCaptureFailed")
      ).length;
      checkpoints[action.name] = {
        atMs: nowMs - startMs,
        messageCount: autoCaptureMessages.length,
        captureCount,
        failureCount: autoCaptureFailureMessages.length,
        mediaCount: mediaDiscoveredMessages.length,
        activeTimers: activeTimers.size,
        domObserverStats: window.__ieltsWorkbenchDomObserver
          ? window.__ieltsWorkbenchDomObserver.getStats()
          : null,
        cacheStats:
          window.__ieltsWorkbenchBridge &&
          typeof window.__ieltsWorkbenchBridge.getCacheStats === "function"
            ? window.__ieltsWorkbenchBridge.getCacheStats()
            : null,
      };
    }
  }

  process.stdout.write(
    JSON.stringify({
      autoCaptureMessages,
      autoCaptureFailureMessages,
      mediaDiscoveredMessages,
      checkpoints,
      captures,
      timeoutDelays,
      intervalDelays,
      activeTimers: activeTimers.size,
      transportStats,
      audioCtorCalls,
    })
  );
}

run().catch((err) => {
  process.stderr.write(String(err && err.stack ? err.stack : err));
  process.exit(1);
});
"""


def _run_bridge(
    *,
    page_url: str,
    actions: list[dict[str, Any]],
    html: str = "<html><head><title>新东方在线雅思</title></head><body></body></html>",
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    initial_ready_state: str = "complete",
    initial_body_null: bool = False,
    enable_media_handler: bool = False,
    enable_mutation_observer: bool = False,
) -> dict[str, Any]:
    runtime = shutil.which("node")
    assert runtime is not None, "node executable not found on PATH"
    payload: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "actions": actions,
        "bridgePath": str(BRIDGE_JS),
        "initialReadyState": initial_ready_state,
        "initialBodyNull": initial_body_null,
        "enableMediaHandler": enable_media_handler,
        "enableMutationObserver": enable_mutation_observer,
    }
    if page_title is not None:
        payload["pageTitle"] = page_title
    if next_data is not None:
        payload["nextData"] = next_data

    res = subprocess.run(
        [runtime, "-e", RESILIENCE_BROWSER_HARNESS],
        input=json.dumps(payload, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"Bridge harness failed:\nstdout: {res.stdout}\nstderr: {res.stderr}"
    return json.loads(res.stdout)


def _invoke_cli(
    subcommand: str,
    payload: Any,
    env: dict[str, str] | None = None,
) -> Any:
    assert CLI_BIN.exists(), f"ielts-cli binary missing at {CLI_BIN}"
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    res = subprocess.run(
        [str(CLI_BIN), subcommand],
        input=json.dumps(payload, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        env=merged_env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, (
        f"ielts-cli {subcommand} failed (rc={res.returncode}):\n"
        f"stdout: {res.stdout}\nstderr: {res.stderr}"
    )
    return json.loads(res.stdout)


class TestAutoCaptureResilience:
    def test_completeness_tier_upgrade_re_dispatches_when_question_data_arrives_late(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            actions=[
                # 1. Result arrives alone first -> Tier 1 dispatch after 800ms
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": {
                        "code": 0,
                        "data": [{"childQuestionCode": "q1", "userAnswer": ["A"], "userResults": ["1"]}],
                    },
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier1"},
                # 2. Full question data with stem + audio arrives late -> upgrades to Tier 2/3 & re-dispatches!
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/p2.mp3",
                                "stem": "<p>" + ("listening passage context " * 15) + "</p>",
                            }
                        },
                    },
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier_upgrade"},
                # 3. Duplicate same-tier fetch does NOT spam a 3rd dispatch
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": {
                        "code": 0,
                        "data": [{"childQuestionCode": "q1", "userAnswer": ["A"], "userResults": ["1"]}],
                    },
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_duplicate_same_tier"},
            ],
        )

        assert outcome["checkpoints"]["after_tier1"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_tier_upgrade"]["messageCount"] == 2
        assert outcome["checkpoints"]["after_duplicate_same_tier"]["messageCount"] == 2
        second_payload = outcome["autoCaptureMessages"][1]["message"]["payload"]
        assert any("getQuestionData" in e["url"] for e in second_payload["network_cache"])

    def test_nack_and_reset_fingerprint_unlock_retry_and_guided_backfill(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial_dispatch"},
                # Swift NACKs incomplete snapshot -> JS clears fp and retries on backoff
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9981",
                    "status": "incomplete",
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_nack_retry"},
                # Guided Backfill clears fingerprint explicitly -> revisiting same result dispatches again
                {"type": "resetFingerprint", "fingerprint": "koolearn:listening:result:9981"},
                {"type": "pushState", "url": "/ielts/practice/listen/"},
                {"type": "pushState", "url": "/ielts/listen/result/?id=4202&test=9981"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_backfill_reset"},
            ],
        )

        assert outcome["checkpoints"]["initial_dispatch"]["messageCount"] == 1
        assert outcome["checkpoints"]["after_nack_retry"]["messageCount"] == 2
        assert outcome["checkpoints"]["after_backfill_reset"]["messageCount"] == 3

    def test_deferred_status_arms_zero_timers_and_incomplete_retry_cap_stops_after_three_retries(
        self,
    ) -> None:
        # 1. "deferred" must keep dispatchedTierByFp intact and arm ZERO retry timers (no 1Hz loop)
        deferred_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9982",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9982",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial"},
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9982",
                    "status": "deferred",
                },
                {"type": "checkpoint", "name": "right_after_deferred"},
                {"type": "advance", "ms": 10000},
                {"type": "checkpoint", "name": "after_10s_deferred"},
                # Higher-tier late question data must STILL upgrade and dispatch cleanly
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/p2.mp3",
                                "stem": "<p>" + ("listening context " * 20) + "</p>",
                            }
                        },
                    },
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier_upgrade"},
            ],
        )
        assert deferred_outcome["checkpoints"]["initial"]["messageCount"] == 1
        assert deferred_outcome["checkpoints"]["right_after_deferred"]["activeTimers"] == 0
        assert deferred_outcome["checkpoints"]["after_10s_deferred"]["messageCount"] == 1
        assert deferred_outcome["checkpoints"]["after_tier_upgrade"]["messageCount"] == 2

        # 2. Repeated "incomplete" NACKs must use bounded backoff [1000, 2000, 4000] and stop after 3 retries
        #    until a genuinely new relevant network payload arrives for the route.
        incomplete_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9983",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9983",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial"},
                # Retry 1 (1000ms)
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9983",
                    "status": "incomplete",
                },
                {"type": "advance", "ms": 1100},
                {"type": "checkpoint", "name": "after_retry1"},
                # Retry 2 (2000ms)
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9983",
                    "status": "incomplete",
                },
                {"type": "advance", "ms": 2100},
                {"type": "checkpoint", "name": "after_retry2"},
                # Retry 3 (4000ms)
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9983",
                    "status": "incomplete",
                },
                {"type": "advance", "ms": 4100},
                {"type": "checkpoint", "name": "after_retry3"},
                # 4th NACK -> retry budget exhausted; MUST arm zero timers and stop!
                {
                    "type": "notifyAutoCaptureResult",
                    "fingerprint": "koolearn:listening:result:9983",
                    "status": "incomplete",
                },
                {"type": "checkpoint", "name": "after_cap_exhausted"},
                {"type": "advance", "ms": 30000},
                {"type": "checkpoint", "name": "after_30s_idle"},
                # New relevant network payload arrives -> resets cap and dispatches cleanly
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "stem": "<p>Full stem hydrated late.</p>",
                            }
                        },
                    },
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_new_network_reset"},
            ],
        )
        assert incomplete_outcome["checkpoints"]["initial"]["captureCount"] == 1
        assert incomplete_outcome["checkpoints"]["after_retry1"]["captureCount"] == 2
        assert incomplete_outcome["checkpoints"]["after_retry2"]["captureCount"] == 3
        assert incomplete_outcome["checkpoints"]["after_retry3"]["captureCount"] == 4
        assert incomplete_outcome["checkpoints"]["after_cap_exhausted"]["activeTimers"] == 0
        assert incomplete_outcome["checkpoints"]["after_cap_exhausted"]["failureCount"] == 1
        assert incomplete_outcome["checkpoints"]["after_30s_idle"]["captureCount"] == 4
        assert incomplete_outcome["checkpoints"]["after_30s_idle"]["failureCount"] == 1
        assert incomplete_outcome["checkpoints"]["after_new_network_reset"]["captureCount"] == 5

        failure = incomplete_outcome["autoCaptureFailureMessages"][0]["message"]
        assert failure["event"] == "autoCaptureFailed"
        assert failure["reason"] == "incomplete_exhausted"
        assert failure["fingerprint"] == "koolearn:listening:result:9983"
        assert failure["pageKind"] == "listening_result"
        assert failure["retries"] == 3
        assert "/ielts/listen/result/" in failure["url"]

    def test_auto_capture_failed_dedup_and_retry_auto_capture_recovery(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9984",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9984",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                # Exhaust 3 NACK retries
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "incomplete"},
                {"type": "advance", "ms": 1100},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "incomplete"},
                {"type": "advance", "ms": 2100},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "incomplete"},
                {"type": "advance", "ms": 4100},
                # 4th NACK triggers autoCaptureFailed once
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "incomplete"},
                # Spurious 5th NACK must be deduplicated (still 1 failure event!)
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "incomplete"},
                {"type": "checkpoint", "name": "after_exhausted"},
                # Explicit retryAutoCapture() clears locks & immediately dispatches a fresh capture
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "right_after_retry"},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:9984", "status": "accepted"},
                {"type": "advance", "ms": 12000},
                {"type": "checkpoint", "name": "after_recovery_accepted"},
            ],
        )

        assert outcome["checkpoints"]["after_exhausted"]["captureCount"] == 4
        assert outcome["checkpoints"]["after_exhausted"]["failureCount"] == 1
        assert outcome["checkpoints"]["right_after_retry"]["captureCount"] == 5
        assert outcome["checkpoints"]["after_recovery_accepted"]["captureCount"] == 5
        assert outcome["checkpoints"]["after_recovery_accepted"]["failureCount"] == 1

        # Writing submit route (/ielts/write/answer/ AFTER saveUserNote status=1) emits incomplete_exhausted
        # while plain /ielts/write/answer/ without formal submit stays completely silent
        write_submit_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html="<html><head><title>剑16 Test 1 Task 2</title></head><body><textarea>Essay body.</textarea></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Essay body.", "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 77801, "status": 1}},
                },
                {"type": "advance", "ms": 1000},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:writing:note:77801", "status": "incomplete"},
                {"type": "advance", "ms": 1100},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:writing:note:77801", "status": "incomplete"},
                {"type": "advance", "ms": 2100},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:writing:note:77801", "status": "incomplete"},
                {"type": "advance", "ms": 4100},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:writing:note:77801", "status": "incomplete"},
                {"type": "checkpoint", "name": "after_writing_exhausted"},
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_writing_retry"},
            ],
        )
        assert write_submit_outcome["checkpoints"]["after_writing_exhausted"]["captureCount"] == 4
        assert write_submit_outcome["checkpoints"]["after_writing_exhausted"]["failureCount"] == 1
        assert write_submit_outcome["checkpoints"]["after_writing_retry"]["captureCount"] == 5
        w_fail = write_submit_outcome["autoCaptureFailureMessages"][0]["message"]
        assert w_fail["event"] == "autoCaptureFailed"
        assert w_fail["reason"] == "incomplete_exhausted"
        assert w_fail["pageKind"] == "writing_submit"
        assert w_fail["fingerprint"] == "koolearn:writing:note:77801"
        assert w_fail["retries"] == 3

    def test_dom_observer_timeout_emits_only_on_result_routes_and_skips_when_accepted_or_non_result(
        self,
    ) -> None:
        # 1. Genuine result route with empty skeleton & no data -> emits dom_observer_timeout at 10s
        timeout_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?test=88101",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            enable_mutation_observer=True,
            actions=[
                {"type": "advance", "ms": 9500},
                {"type": "checkpoint", "name": "before_10s"},
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_10s"},
                {"type": "advance", "ms": 15000},
                {"type": "checkpoint", "name": "after_25s"},
                # Hydrate data & invoke retryAutoCapture() -> recovers cleanly
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88101",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["TRUE"]}]},
                },
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_manual_retry"},
            ],
        )
        assert timeout_outcome["checkpoints"]["before_10s"]["failureCount"] == 0
        assert timeout_outcome["checkpoints"]["after_10s"]["failureCount"] == 1
        assert timeout_outcome["checkpoints"]["after_25s"]["failureCount"] == 1
        assert timeout_outcome["checkpoints"]["after_manual_retry"]["captureCount"] == 1
        timeout_ev = timeout_outcome["autoCaptureFailureMessages"][0]["message"]
        assert timeout_ev["event"] == "autoCaptureFailed"
        assert timeout_ev["reason"] == "dom_observer_timeout"
        assert timeout_ev["pageKind"] == "reading_result"
        assert "/ielts/read/result/" in timeout_ev["url"]

        # 2. Result route where capture IS accepted before 10s -> ZERO dom_observer_timeout
        accepted_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=88102",
            html="<html><head><title>剑16 Test 1 Part 1</title></head><body><h1>剑16 Test 1 Part 1</h1></body></html>",
            enable_mutation_observer=True,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88102",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1000},
                {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:88102", "status": "accepted"},
                {"type": "advance", "ms": 15000},
            ],
        )
        assert len(accepted_outcome["autoCaptureFailureMessages"]) == 0

        # 3. Non-result routes (catalog, login, /end, active /answer, mock /result hub) -> NEVER emit failure
        non_result_urls = [
            "https://liuxue.koolearn.com/ielts/practice/listen/",
            "https://login.koolearn.com/sso/login",
            "https://liuxue.koolearn.com/ielts/listen/end/?test=88103",
            "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            "https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            "https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
        ]
        for url in non_result_urls:
            non_res = _run_bridge(
                page_url=url,
                html="<html><body><div>Page</div></body></html>",
                enable_mutation_observer=True,
                actions=[
                    {"type": "advance", "ms": 15000},
                    # Even a spurious incomplete NACK on a non-result route must NOT emit autoCaptureFailed
                    {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:999", "status": "incomplete"},
                    {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:999", "status": "incomplete"},
                    {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:999", "status": "incomplete"},
                    {"type": "notifyAutoCaptureResult", "fingerprint": "koolearn:listening:result:999", "status": "incomplete"},
                ],
            )
            assert non_res["autoCaptureFailureMessages"] == [], (
                f"Non-result route {url} unexpectedly emitted autoCaptureFailed: {non_res['autoCaptureFailureMessages']}"
            )

    def test_multipart_mock_lazy_tabs_upgrade_past_tier3_when_parts_2_to_4_load(self) -> None:
        def make_part_payload(part_num: int) -> dict[str, Any]:
            q_start = (part_num - 1) * 10 + 1
            children = [
                {
                    "serialNumber": f"mock1_tl_p{part_num}_q{q}",
                    "questionType": "listening_gap_filling",
                    "question": {
                        "stem": f"<p>{q} Fill in {{{{response}}}}.</p>",
                        "validation": {"valid_response": {"value": [f"ans{q}"]}},
                    },
                }
                for q in range(q_start, q_start + 10)
            ]
            return {
                "code": 0,
                "data": {
                    "questionInfo": {
                        "id": 9100 + part_num,
                        "category": "listen",
                        "ieltsName": f"剑18 模考1 Part {part_num}",
                        "questionName": f"Part {part_num}",
                        "serialNumber": f"ielts--mock1_tl_p{part_num}",
                        "audioUrl": f"https://chuguo-cos.koocdn.com/ielts/mock1_p{part_num}.mp3",
                        "stem": "<p>" + (f"Part {part_num} listening stem context " * 12) + "</p>",
                        "lyric": [{"sortNum": 1, "startTime": 0, "endTime": 5000, "entext": f"Part {part_num} audio script."}],
                        "questionIndex": [{"displayName": str(q)} for q in range(q_start, q_start + 10)],
                        "question": {"children": children},
                    }
                },
            }

        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/listen/?test=55010",
            html="<html><head><title>剑18 模考1 听力解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55010",
                    "responseBody": {
                        "code": 0,
                        "data": [
                            {"childQuestionCode": f"mock1_tl_p{p}_q{q}", "userAnswer": [f"ans{q}"], "userResults": ["1"]}
                            for p in range(1, 5)
                            for q in range((p - 1) * 10 + 1, p * 10 + 1)
                        ],
                    },
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p1",
                    "responseBody": make_part_payload(1),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_part1"},
                # Lazy tab click -> Part 2 arrives (MUST upgrade even though Part 1 already hit Tier 3!)
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p2",
                    "responseBody": make_part_payload(2),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_part2"},
                # Lazy tab clicks -> Parts 3 and 4 arrive
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p3",
                    "responseBody": make_part_payload(3),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_part3"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p4",
                    "responseBody": make_part_payload(4),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_part4"},
                # Re-clicking Part 1 (already loaded) must NOT emit a 5th duplicate capture!
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p1",
                    "responseBody": make_part_payload(1),
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_reclick_part1"},
            ],
        )

        assert outcome["checkpoints"]["after_part1"]["captureCount"] == 1
        assert outcome["checkpoints"]["after_part2"]["captureCount"] == 2
        assert outcome["checkpoints"]["after_part3"]["captureCount"] == 3
        assert outcome["checkpoints"]["after_part4"]["captureCount"] == 4
        assert outcome["checkpoints"]["after_reclick_part1"]["captureCount"] == 4

        final_payload = outcome["autoCaptureMessages"][3]["message"]["payload"]
        all_urls = [e["url"] for e in final_payload["network_cache"]] + [e["url"] for e in final_payload["pinned_cache"]]
        for part_num in range(1, 5):
            assert any(f"ielts--mock1_tl_p{part_num}" in u for u in all_urls), (
                f"Part {part_num} missing from final upgraded mock payload"
            )

        # Also verify Mock Reading /analysis/read/ lazy tab loading (Passage 1 -> Passage 2 -> Passage 3)
        def make_reading_passage(part_num: int, q_start: int, q_end: int) -> dict[str, Any]:
            return {
                "code": 0,
                "data": {
                    "questionInfo": {
                        "id": 9200 + part_num,
                        "category": "read",
                        "ieltsName": f"剑18 模考1 Passage {part_num}",
                        "questionName": f"Passage {part_num}",
                        "serialNumber": f"ielts--mock1_yd_p{part_num}",
                        "stem": "<p>" + (f"Reading passage {part_num} academic text " * 15) + "</p>",
                        "questionIndex": [{"displayName": str(q)} for q in range(q_start, q_end + 1)],
                        "question": {
                            "children": [
                                {
                                    "serialNumber": f"mock1_yd_p{part_num}_q{q}",
                                    "questionType": "reading_gap_filling",
                                    "question": {
                                        "stem": f"<p>{q} Blank {{{{response}}}}.</p>",
                                        "validation": {"valid_response": {"value": [f"r{q}"]}},
                                    },
                                }
                                for q in range(q_start, q_end + 1)
                            ]
                        },
                    }
                },
            }

        read_outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
            html="<html><head><title>剑18 模考1 阅读解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55011",
                    "responseBody": {"code": 0, "data": [{"childQuestionCode": "mock1_yd_p1_q1", "userAnswer": ["r1"], "userResults": ["1"]}]},
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p1",
                    "responseBody": make_reading_passage(1, 1, 13),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "read_p1"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p2",
                    "responseBody": make_reading_passage(2, 14, 26),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "read_p2"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p3",
                    "responseBody": make_reading_passage(3, 27, 40),
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "read_p3"},
            ],
        )
        assert read_outcome["checkpoints"]["read_p1"]["captureCount"] == 1
        assert read_outcome["checkpoints"]["read_p2"]["captureCount"] == 2
        assert read_outcome["checkpoints"]["read_p3"]["captureCount"] == 3

    def test_cold_load_ssr_result_and_writing_report_auto_capture_without_pushstate(self) -> None:
        # 1. Cold-load SSR Reading Result (document starts in "loading", then DOMContentLoaded fires)
        rows_html = "".join(
            f'<div class="question-item" data-qnum="{i}" data-part="1">'
            f'<span class="q-num">{i}</span>'
            f'<span class="user-answer">TRUE</span>'
            f'<span class="correct-answer">TRUE</span>'
            f"</div>"
            for i in range(1, 14)
        )
        reading_ssr_html = (
            "<html><head><title>剑16 Test 1 Passage 1</title></head><body>"
            f"<h1>剑16 Test 1 Passage 1</h1>{rows_html}</body></html>"
        )
        read_ssr = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?test=7742",
            html=reading_ssr_html,
            initial_ready_state="loading",
            actions=[
                {"type": "domContentLoaded"},
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(read_ssr["autoCaptureMessages"]) == 1
        assert "7742" in read_ssr["autoCaptureMessages"][0]["message"]["source_fingerprint"]

        # 2. Cold-load SSR Writing Report /ielts/write/report/8812
        write_html = (
            "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
            '<div class="writing-prompt">Some people believe public transport should be free.</div>'
            '<div class="my-answer-warp"><div class="text-box"><p>Free public transit eases congestion.</p></div></div>'
            "</body></html>"
        )
        write_ssr = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/report/8812",
            html=write_html,
            initial_ready_state="loading",
            actions=[
                {"type": "domContentLoaded"},
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(write_ssr["autoCaptureMessages"]) == 1
        assert "8812" in write_ssr["autoCaptureMessages"][0]["message"]["source_fingerprint"]

    def test_fast_post_submit_redirect_flushes_pending_auto_capture_before_leave(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss both views on remote work.</div>'
                "<textarea>Remote work improves flexibility while requiring strong communication.</textarea>"
                "</body></html>"
            ),
            actions=[
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Remote work...", "status": 1},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 77100, "status": 1}},
                },
                # Redirect away after only 80ms (< 800ms debounce!)
                {"type": "advance", "ms": 80},
                {"type": "pushState", "url": "/ielts/practice/write/"},
                {"type": "advance", "ms": 2000},
            ],
        )

        assert len(outcome["autoCaptureMessages"]) == 1
        msg = outcome["autoCaptureMessages"][0]["message"]
        assert "77100" in msg["source_fingerprint"]
        assert "/ielts/write/answer/" in msg["payload"]["source_url"]

    def test_fetch_request_object_with_string_status_one_triggers_writing_auto_capture(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss renewable energy investments.</div>'
                "<textarea>Renewable energy reduces long-term carbon emissions.</textarea>"
                "</body></html>"
            ),
            actions=[
                # String status "0" via Request object -> must stay silent
                {
                    "type": "fetch",
                    "useRequestObject": True,
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Draft...", "status": "0"},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 88200, "status": "0"}},
                },
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_draft_request"},
                # String status "1" via Request object -> MUST trigger auto-capture
                {
                    "type": "fetch",
                    "useRequestObject": True,
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Final essay...", "status": "1"},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 88201, "status": "1"}},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_submit_request"},
            ],
        )

        assert outcome["checkpoints"]["after_draft_request"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_submit_request"]["messageCount"] == 1
        assert "88201" in outcome["autoCaptureMessages"][0]["message"]["source_fingerprint"]

    def test_mock_summary_hub_suppresses_premature_popup_while_analysis_subpage_captures(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
            html="<html><head><title>模考总报告</title></head><body><h1>模考总报告</h1></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mock/getMockReport?testResultId=55001",
                    "responseBody": {"code": 0, "data": {"testResultId": 55001, "labelName": "剑18 模考1"}},
                },
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "on_summary_hub"},
                # Entering /analysis/listen/ MUST trigger cleanly
                {"type": "pushState", "url": "/ielts/newmock/analysis/listen/?test=55001"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55001",
                    "responseBody": {"code": 0, "data": [{"userAnswer": ["A"], "userResults": ["1"]}]},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "on_analysis_listen"},
            ],
        )

        assert outcome["checkpoints"]["on_summary_hub"]["messageCount"] == 0
        assert outcome["checkpoints"]["on_analysis_listen"]["messageCount"] == 1

    def test_pinned_cache_rescues_question_data_after_twenty_noisy_calls_and_ignores_prefetch_header(
        self,
    ) -> None:
        actions: list[dict[str, Any]] = [
            {
                "type": "fetch",
                "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                "responseBody": {"code": 0, "data": {"questionInfo": {"id": 4202, "questionName": "Test 1 Part 2"}}},
            },
            # Next.js prefetch with explicit prefetch header -> must NOT enter network_cache
            {
                "type": "fetch",
                "url": "/_next/data/build2026/ielts/listen/answer.json?id=9999",
                "headers": {"x-nextjs-prefetch": "1"},
                "responseBody": {
                    "pageProps": {"question": {"id": "9999", "ieltsName": "剑19 Test 4 Part 4"}}
                },
            },
        ]
        # 20 generic API calls rotate out the 15-entry FIFO ring buffer
        for idx in range(1, 21):
            actions.append(
                {
                    "type": "fetch",
                    "url": f"/api/question/item/{idx}",
                    "responseBody": {"seq": idx},
                }
            )
        actions.append({"type": "manualCapture", "name": "after_rotation"})

        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=90003001",
            actions=actions,
        )
        cap = outcome["captures"]["after_rotation"]
        assert len(cap["network_cache"]) == 15
        assert not any("9999" in e["url"] for e in cap["network_cache"])
        assert any("getQuestionData" in e["url"] for e in cap["pinned_cache"])


class TestDomNoiseEliminationAndProactiveMediaDiscovery:
    def test_hidden_clutter_filtered_and_nested_lyric_wrap_deduplicated_and_multi_chart_extracted(
        self,
    ) -> None:
        html = (
            "<html><head><title>剑16 Test 1 Task 1</title></head><body>"
            '<h1 data-ielts-wb-clutter="1">VIP尊享课程广告</h1>'
            '<h2 style="display:none">Hidden Promo Heading</h2>'
            "<h1>Real Passage Heading</h1>"
            '<div class="stem-question">'
            "<p>Compare the two charts below.</p>"
            '<img src="https://uploadimg.koolearn.com/ielts/chart1.png" alt="Chart 1" />'
            '<img src="https://uploadimg.koolearn.com/ielts/chart2.png" alt="Chart 2" />'
            '<img src="https://img.koocdn.com/vip-04-banner.png" alt="VIP" />'
            "</div>"
            "<textarea>Overall, both figures increased sharply over the period.</textarea>"
            '<div class="style_outer_lyric-wrap__abc">'
            '<div class="style_inner_lyric-wrap__def"><p>Speaker: Good morning everyone.</p></div>'
            "</div>"
            "</body></html>"
        )
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4191",
            html=html,
            actions=[{"type": "manualCapture", "name": "cap"}],
        )
        dom = outcome["captures"]["cap"]["dom"]
        assert dom["headings"] == ["Real Passage Heading"]
        assert dom["writing"]["image_url"] == "https://uploadimg.koolearn.com/ielts/chart1.png"
        assert dom["writing"]["image_urls"] == [
            "https://uploadimg.koolearn.com/ielts/chart1.png",
            "https://uploadimg.koolearn.com/ielts/chart2.png",
        ]
        assert len(dom["transcripts"]) == 1
        assert "Good morning everyone." in dom["transcripts"][0]

    def test_proactive_media_discovery_clones_on_practice_pages_only_and_deduplicates_with_zero_extra_fetches(
        self,
    ) -> None:
        # 1. Catalog page MUST emit zero media_discovered events and zero timers
        catalog = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=(
                "<html><body>"
                '<audio src="https://chuguo-cos.koocdn.com/ielts/catalog_preview.mp3"></audio>'
                "</body></html>"
            ),
            enable_media_handler=True,
            actions=[{"type": "advance", "ms": 5000}],
        )
        assert catalog["mediaDiscoveredMessages"] == []
        assert catalog["activeTimers"] == 0
        assert catalog["transportStats"] == {"fetchCalls": 0, "xhrCalls": 0}

        # 2. Active practice page discovers audio (network + Audio() hook) & chart images (filtering VIP), deduplicated!
        practice = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div class='stem-question'><img src='https://uploadimg.koolearn.com/ielts/map1.png' /><img src='https://img.koocdn.com/vip-04.png' alt='VIP' /></div></body></html>",
            enable_media_handler=True,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3",
                                "stem": '<img src="https://uploadimg.koolearn.com/ielts/map1.png" />',
                            }
                        },
                    },
                },
                # Calling new Audio() with same URL must deduplicate; new URL must dispatch
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3"},
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3"},
                {"type": "manualCapture", "name": "cap"},
            ],
        )

        # Bridge must remain strictly passive (only the single page fetch)
        assert practice["transportStats"] == {"fetchCalls": 1, "xhrCalls": 0}

        discovered_pairs: list[tuple[str, str]] = []
        for entry in practice["mediaDiscoveredMessages"]:
            msg = entry["message"]
            assert msg["type"] == "media_discovered"
            for item in msg["urls"]:
                discovered_pairs.append((item["kind"], item["url"]))

        # Exact deduplicated set: map1.png (once), p2.mp3 (once), p3.mp3 (once), zero vip-04.png!
        assert len(discovered_pairs) == len(set(discovered_pairs))
        assert ("image", "https://uploadimg.koolearn.com/ielts/map1.png") in discovered_pairs
        assert ("audio", "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3") in discovered_pairs
        assert ("audio", "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3") in discovered_pairs
        assert not any("vip-04" in u for _, u in discovered_pairs)

        # Passive Audio() hook also populates dom.observed_audio_urls
        obs_audio = practice["captures"]["cap"]["dom"]["observed_audio_urls"]
        assert "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3" in obs_audio
        assert "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3" in obs_audio

    def test_proactive_audio_discovery_walks_data_pageprops_and_deep_children_audio_info(
        self,
    ) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Listening Practice</div></body></html>",
            enable_media_handler=True,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "question": {
                                    "children": [
                                        {
                                            "questionInfo": {
                                                "audioInfo": {
                                                    "url": "https://chuguo-cos.koocdn.com/ielts/deep_child_p1.mp3"
                                                }
                                            }
                                        }
                                    ],
                                    "listeningInfos": [
                                        {"url": "https://chuguo-cos.koocdn.com/ielts/list_info_p2.mp3"}
                                    ],
                                },
                            }
                        },
                    },
                },
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/listen/answer.json?id=4202",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": 4202,
                                "audioUrl": "/upload/ielts/ssr_part3.mp3",
                            }
                        }
                    },
                },
            ],
        )

        discovered_audio = {
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"]
            for item in entry["message"]["urls"]
            if item["kind"] == "audio"
        }
        assert "https://chuguo-cos.koocdn.com/ielts/deep_child_p1.mp3" in discovered_audio
        assert "https://chuguo-cos.koocdn.com/ielts/list_info_p2.mp3" in discovered_audio
        assert "https://liuxue.koolearn.com/upload/ielts/ssr_part3.mp3" in discovered_audio

    def test_spa_navigation_discovers_pre_pushstate_next_data_and_post_hydration_dom_media(
        self,
    ) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/practice/write/",
            html="<html><body><div>Writing Catalog</div></body></html>",
            enable_media_handler=True,
            actions=[
                # Next.js <Link> pre-fetches /_next/data/ BEFORE history.pushState
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/write/answer.json?id=4191",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": 4191,
                                "stem": '<p>Chart</p><img src="https://uploadimg.koolearn.com/ielts/spa_chart1.png" />',
                            }
                        }
                    },
                },
                {"type": "checkpoint", "name": "still_on_catalog"},
                # SPA transitions to active writing practice with empty skeleton DOM initially
                {
                    "type": "pushState",
                    "url": "/ielts/write/answer/?id=4191",
                    "html": "<html><body><div>Hydrating...</div></body></html>",
                },
                {"type": "checkpoint", "name": "right_after_pushstate"},
                # React finishes mounting DOM chart 250ms after pushState; 600ms post-hydration scan catches it!
                {"type": "advance", "ms": 250},
                {
                    "type": "setHtml",
                    "html": (
                        "<html><body><div class='stem-question'>"
                        "<img src='/upload/ielts/hydrated_chart2.png' />"
                        "</div></body></html>"
                    ),
                },
                {"type": "advance", "ms": 500},
                {"type": "checkpoint", "name": "after_hydration_scan"},
                # Leaving back to catalog clears any media discovery timer cleanly
                {
                    "type": "pushState",
                    "url": "/ielts/practice/write/",
                    "html": "<html><body><div>Writing Catalog</div></body></html>",
                },
                {"type": "checkpoint", "name": "back_on_catalog"},
            ],
        )

        assert outcome["checkpoints"]["still_on_catalog"]["mediaCount"] == 0
        assert outcome["checkpoints"]["right_after_pushstate"]["mediaCount"] >= 1
        assert outcome["checkpoints"]["back_on_catalog"]["activeTimers"] == 0

        discovered_images = {
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"]
            for item in entry["message"]["urls"]
            if item["kind"] == "image"
        }
        assert "https://uploadimg.koolearn.com/ielts/spa_chart1.png" in discovered_images
        assert "https://liuxue.koolearn.com/upload/ielts/hydrated_chart2.png" in discovered_images

    def test_zero_arg_new_audio_preserves_empty_arguments_without_undefined_src(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Listening</div></body></html>",
            enable_media_handler=True,
            actions=[
                {"type": "newAudioNoArg"},
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/p4.mp3"},
            ],
        )
        calls = outcome["audioCtorCalls"]
        assert len(calls) == 2
        assert calls[0]["argCount"] == 0
        assert calls[0]["hadUndefinedArg"] is False
        assert calls[0]["src"] == ""
        assert calls[1]["argCount"] == 1
        assert calls[1]["src"] == "https://chuguo-cos.koocdn.com/ielts/p4.mp3"

        discovered_audio = [
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"]
            for item in entry["message"]["urls"]
            if item["kind"] == "audio"
        ]
        assert discovered_audio == ["https://chuguo-cos.koocdn.com/ielts/p4.mp3"]

    def test_cross_passage_hover_prefetch_never_emits_media_for_unopened_passage(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Active Listening 4202</div></body></html>",
            enable_media_handler=True,
            actions=[
                # 1. Active passage 4202 loads its own audio -> MUST discover
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/active_4202.mp3",
                            }
                        },
                    },
                },
                # 2. Unflagged Next.js <Link> hover prefetch for another passage 4203 (NO prefetch header!)
                #    MUST NOT trigger proactive media cloning while still on 4202!
                {
                    "type": "fetch",
                    "url": "/_next/data/build2026/ielts/listen/answer.json?id=4203",
                    "responseBody": {
                        "pageProps": {
                            "question": {
                                "id": 4203,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/hovered_4203.mp3",
                                "stem": '<img src="https://uploadimg.koolearn.com/ielts/hovered_4203_map.png" />',
                            }
                        }
                    },
                },
                # 3. Cross-passage API response for 4204 while still on 4202 -> MUST NOT discover
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4204",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4204,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/other_4204.mp3",
                            }
                        },
                    },
                },
                {"type": "checkpoint", "name": "still_on_4202"},
                # 4. User ACTUALLY navigates to 4203 -> NOW cached 4203 media IS discovered cleanly!
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=4203",
                    "html": "<html><body><div>Active Listening 4203</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_navigating_to_4203"},
                # 5. User navigates back to 4202 -> route-scoped dedup resets so 4202 can re-emit cleanly
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=4202",
                    "html": "<html><body><div>Active Listening 4202</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_returning_to_4202"},
            ],
        )

        # Before navigating to 4203: ONLY active_4202.mp3 was discovered (ZERO hovered_4203 or other_4204!)
        first_batch_count = outcome["checkpoints"]["still_on_4202"]["mediaCount"]
        assert first_batch_count == 1
        urls_while_on_4202 = {
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"][:first_batch_count]
            for item in entry["message"]["urls"]
        }
        assert urls_while_on_4202 == {"https://chuguo-cos.koocdn.com/ielts/active_4202.mp3"}

        # After navigating to 4203: 4203's audio + map ARE discovered (and still ZERO 4204!)
        second_batch_count = outcome["checkpoints"]["after_navigating_to_4203"]["mediaCount"]
        assert second_batch_count > first_batch_count
        urls_after_4203 = {
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"][first_batch_count:second_batch_count]
            for item in entry["message"]["urls"]
        }
        assert "https://chuguo-cos.koocdn.com/ielts/hovered_4203.mp3" in urls_after_4203
        assert "https://uploadimg.koolearn.com/ielts/hovered_4203_map.png" in urls_after_4203
        assert "https://chuguo-cos.koocdn.com/ielts/other_4204.mp3" not in urls_after_4203

        # After returning to 4202: re-emits 4202 cleanly (so a skipped page whose dwell was cancelled still clones!)
        third_batch_count = outcome["checkpoints"]["after_returning_to_4202"]["mediaCount"]
        assert third_batch_count > second_batch_count
        urls_on_return = {
            item["url"]
            for entry in outcome["mediaDiscoveredMessages"][second_batch_count:third_batch_count]
            for item in entry["message"]["urls"]
        }
        assert "https://chuguo-cos.koocdn.com/ielts/active_4202.mp3" in urls_on_return


class TestParserCompletenessAndPrecision:
    def test_cam16_listening_resilience_fixture_multi_mcq_map_image_table_entities_and_variants(
        self,
    ) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "koolearn_cam16_listening_resilience_payload.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_cli("parse-capture", fixture)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑16 Test 1 Part 2"
        assert "剑19" not in parsed["test_name"]
        assert parsed["total_questions"] == 6

        by_q = {item["q_num"]: item for item in parsed["items"]}

        # 1. Semicolon answer variants: raw correct_answer preserved, h matches "H;h;"
        assert by_q[15]["correct_answer"] == "H;h;"
        assert by_q[15]["user_answer"] == "h"
        assert by_q[15]["is_correct"] is True
        assert by_q[16]["correct_answer"] == "G;g;"
        assert by_q[16]["user_answer"] == "F"
        assert by_q[16]["is_correct"] is False

        # 2. Unordered multi_mcq alignment: {B, C} vs {C, E} -> Q21 C/C True, Q22 B/E False (1/2 exact)
        assert by_q[21]["question_type"] == "multi_mcq"
        assert by_q[21]["correct_answer"] == "C"
        assert by_q[21]["user_answer"] == "C"
        assert by_q[21]["is_correct"] is True
        assert by_q[22]["correct_answer"] == "E"
        assert by_q[22]["user_answer"] == "B"
        assert by_q[22]["is_correct"] is False

        # 3. Table completion + inline HTML + entities + British/American variants
        assert by_q[23]["correct_answer"] == "practice;practise;"
        assert by_q[23]["user_answer"] == "practise"
        assert by_q[23]["is_correct"] is True
        assert by_q[24]["correct_answer"] == "harbour;harbor;"
        assert by_q[24]["user_answer"] == "harbor"
        assert by_q[24]["is_correct"] is True

        # Inline <strong>A-G</strong>. -> "A-G." (no stray space before period!)
        assert "A-G." in by_q[15]["question_text"]
        assert "A-G ." not in by_q[15]["question_text"]

        # Table cell structure (" | ") and decoded entities (£, ..., ’)
        table_stem = by_q[23]["question_text"]
        assert " | " in table_stem
        assert "£50" in table_stem
        assert "..." in table_stem
        assert "Architect’s" in table_stem
        assert "23 ___," in table_stem

        # Total raw score: Q15(1) + Q16(0) + Q21(1) + Q22(0) + Q23(1) + Q24(1) = 4
        assert parsed["raw_score"] == 4

        # 4. Listening Map <img src> extracted into QuestionGroup.image_urls (VIP filtered out)
        assert len(parsed["materials"]) >= 1
        all_group_images: list[str] = []
        for mat in parsed["materials"]:
            for grp in mat.get("question_groups", []):
                all_group_images.extend(grp.get("image_urls") or [])
        assert "https://uploadimg.koolearn.com/ielts/cam16_t1_p2_map.png" in all_group_images
        assert not any("vip-04" in u for u in all_group_images)

    def test_cam16_writing_two_charts_c16_t1_t1_title_and_html_paragraphs(self) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "koolearn_writing_cam16_two_charts_payload.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_cli("parse-capture", fixture)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task1"
        assert parsed["test_name"] == "剑16 Test 1 Task 1"
        assert parsed["image_url"] == "https://uploadimg.koolearn.com/ielts/c16_t1_t1_chart1.png"
        assert parsed["extra_image_urls"] == ["https://uploadimg.koolearn.com/ielts/c16_t1_t1_chart2.png"]
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=55601"
        assert parsed["duration_sec"] == 1210
        assert "<p>" not in parsed["essay_text"]
        assert "\n\n" in parsed["essay_text"]
        assert "Old incomplete draft" not in parsed["essay_text"]

    def test_pinned_cache_rescues_structured_parse_when_ring_buffer_evicted_question_data(self) -> None:
        fixture = json.loads(
            (FIXTURES_DIR / "koolearn_cam16_listening_resilience_payload.json").read_text(encoding="utf-8")
        )
        # Move getQuestionData & getIeltsTreeName into pinned_cache, leaving only result in network_cache
        pinned = [
            e
            for e in fixture["network_cache"]
            if "getQuestionData" in e["url"] or "getIeltsTreeName" in e["url"]
        ]
        ring = [e for e in fixture["network_cache"] if "getTestResultInfoByResultId" in e["url"]]
        fixture["pinned_cache"] = pinned
        fixture["network_cache"] = ring

        parsed = _invoke_cli("parse-capture", fixture)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑16 Test 1 Part 2"
        assert parsed["total_questions"] == 6
        assert parsed["raw_score"] == 4

    def test_root_relative_audio_and_image_urls_resolve_against_source_origin(self) -> None:
        # 1. Listening fixture with root-relative audioUrl & map <img src="/upload/..."> on ielts.koolearn.com
        listening = json.loads(
            (FIXTURES_DIR / "koolearn_cam16_listening_resilience_payload.json").read_text(encoding="utf-8")
        )
        listening["source_url"] = "https://ielts.koolearn.com/ielts/listen/result/?id=4202&test=90003001"
        for entry in listening["network_cache"]:
            if "getQuestionData" in entry["url"]:
                q_info = entry["body"]["data"]["questionInfo"]
                q_info["audioUrl"] = "/upload/ielts/cam16_t1_p2_rel.mp3"
                q_info["question"]["children"][1]["question"]["stem"] = (
                    q_info["question"]["children"][1]["question"]["stem"].replace(
                        "https://uploadimg.koolearn.com/ielts/cam16_t1_p2_map.png",
                        "/upload/ielts/cam16_t1_p2_map_rel.png",
                    )
                )
        listening["dom"]["observed_audio_urls"] = ["/upload/ielts/cam16_t1_p2_rel.mp3"]

        parsed_listening = _invoke_cli("parse-capture", listening)
        assert parsed_listening["mode"] == "structured"
        assert parsed_listening["materials"][0]["audio_url"] == (
            "https://ielts.koolearn.com/upload/ielts/cam16_t1_p2_rel.mp3"
        )
        all_group_images = [
            url
            for mat in parsed_listening["materials"]
            for grp in mat.get("question_groups", [])
            for url in (grp.get("image_urls") or [])
        ]
        assert "https://ielts.koolearn.com/upload/ielts/cam16_t1_p2_map_rel.png" in all_group_images

        # 2. Writing fixture with root-relative chart image URLs on liuxue.koolearn.com
        writing = json.loads(
            (FIXTURES_DIR / "koolearn_writing_cam16_two_charts_payload.json").read_text(encoding="utf-8")
        )
        for entry in writing["network_cache"]:
            if "getQuestionData" in entry["url"]:
                entry["body"]["data"]["questionInfo"]["stem"] = (
                    "<p>Compare the two charts.</p>"
                    '<img src="/upload/ielts/c16_t1_t1_chart1_rel.png" />'
                    '<img src="/upload/ielts/c16_t1_t1_chart2_rel.png" />'
                )
        writing["dom"]["writing"] = {
            "image_url": "/upload/ielts/c16_t1_t1_chart1_rel.png",
            "image_urls": [
                "/upload/ielts/c16_t1_t1_chart1_rel.png",
                "/upload/ielts/c16_t1_t1_chart2_rel.png",
            ],
        }

        parsed_writing = _invoke_cli("parse-capture", writing)
        assert parsed_writing["mode"] == "structured"
        assert parsed_writing["image_url"] == "https://liuxue.koolearn.com/upload/ielts/c16_t1_t1_chart1_rel.png"
        assert parsed_writing["extra_image_urls"] == [
            "https://liuxue.koolearn.com/upload/ielts/c16_t1_t1_chart2_rel.png"
        ]


class TestProactiveMediaPersistenceContract:
    def test_proactively_indexed_media_survives_orphan_pruning_and_hits_cache_instantly(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "proactive_media.db"
        env = {"IELTS_DB_PATH": str(db_path)}
        # Initialize DB
        _invoke_cli("practice-logs", {}, env=env)

        remote_audio = "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3"
        fake_mp3 = base64.b64encode(b"ID3\x03\x00\x00\x00\x00\x00\x00\x00" + b"\x00" * 64).decode("ascii")

        saved = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "audio",
                "base64": fake_mp3,
                "file_extension": "mp3",
                "remote_url": remote_audio,
            },
            env=env,
        )
        rel_path = saved["relative_path"]
        assert rel_path.startswith("attachments/audio/")

        # Lookup succeeds via both https and http variants
        hit_https = _invoke_cli(
            "attachment-index",
            {"action": "lookup", "remote_url": remote_audio},
            env=env,
        )
        hit_http = _invoke_cli(
            "attachment-index",
            {"action": "lookup", "remote_url": remote_audio.replace("https://", "http://")},
            env=env,
        )
        assert hit_https["relative_path"] == rel_path
        assert hit_http["relative_path"] == rel_path

        # Running orphan pruning with minimum_age_seconds=0 MUST NOT delete proactively cloned audio!
        pruned = _invoke_cli("attachment-prune", {"minimum_age_seconds": 0}, env=env)
        assert pruned["deleted"] == 0

        abs_file = tmp_path / rel_path
        assert abs_file.exists() and abs_file.stat().st_size > 0


# ---------------------------------------------------------------------------
# Stage 3 Zero-Manual-Capture Stability & Resilience Regressions (#46 §2.2)
# ---------------------------------------------------------------------------


class TestStage3ZeroManualCaptureStability:
    def test_writing_submit_after_listening_never_hijacks_stale_listening_fingerprint(self) -> None:
        """Stage 3 Item #1:
        SPA-navigating from a Listening result (with getTestResultInfoByResultId testResultId=999111)
        to a Writing answer route and submitting saveUserNote without writingNoteId MUST compute
        koolearn:writing:hash:... and NEVER hijack stale Listening testResultId 999111."""
        listening_result_body = {
            "code": 0,
            "data": {
                "testResultId": 999111,
                "score": 8,
                "testResultProcessVos": [
                    {
                        "childQuestionCode": "G1",
                        "userAnswer": json.dumps(["library"]),
                        "userResults": ["1"],
                    }
                ],
            },
        }
        writing_essay = (
            "Modern cities face rapid demographic shifts and mounting infrastructure demands. "
            "While public transit investment requires substantial initial capital, long-term economic "
            "and environmental benefits outweigh short-term budgetary concerns across urban regions."
        )
        writing_html = (
            "<html><head><title>剑19 Test 2 Writing Task 2</title></head><body>"
            '<div class="writing-prompt">Some people think governments should invest more in railways than roads.</div>'
            f'<textarea class="writing-editor">{writing_essay}</textarea>'
            "</body></html>"
        )
        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12401&test=999111",
            html="<html><head><title>剑19 Test 1 Listening Part 1</title></head><body><h1>Listening Result</h1></body></html>",
            enable_mutation_observer=True,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=999111",
                    "responseBody": listening_result_body,
                },
                {"type": "advance", "ms": 300},
                {
                    "type": "pushState",
                    "url": "https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
                    "html": writing_html,
                    "pageTitle": "剑19 Test 2 Writing Task 2",
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/write/saveUserNote",
                    "method": "POST",
                    "requestBody": {
                        "id": 12452,
                        "status": 1,
                        "content": writing_essay,
                    },
                    "responseBody": {"code": 0, "data": {"saved": True}},
                },
                {"type": "advance", "ms": 950},
                {"type": "manualCapture", "name": "writing_after_submit"},
            ],
        )

        writing_msgs = [
            m["message"]
            for m in res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict)
            and m["message"].get("event") != "autoCaptureFailed"
            and "/ielts/write/" in str((m["message"].get("payload") or {}).get("source_url", ""))
        ]
        assert len(writing_msgs) >= 1, f"Expected writing auto-capture message, got {res['autoCaptureMessages']}"
        fp = writing_msgs[-1]["source_fingerprint"]
        assert fp.startswith("koolearn:writing:hash:"), f"Expected writing hash fingerprint, got {fp!r}"
        assert "999111" not in fp, f"Writing fingerprint hijacked stale listening testResultId: {fp!r}"

        manual_fp = res["captures"]["writing_after_submit"]["source_fingerprint"]
        assert manual_fp.startswith("koolearn:writing:hash:"), f"Manual capture fingerprint mismatch: {manual_fp!r}"
        assert "999111" not in manual_fp

    def test_pinned_result_survives_ring_eviction_and_still_triggers_late_question_data(self) -> None:
        """Stage 3 Item #2:
        After 25 noisy API calls evict the 20-entry networkCache ring buffer, getTestResultInfoByResultId
        remains in pinnedCacheByPassage and late getQuestionData MUST still trigger Tier 3 auto-capture."""
        result_body = {
            "code": 0,
            "data": {
                "testResultId": 881122,
                "testResultProcessVos": [
                    {
                        "childQuestionCode": "G-EVICT-1",
                        "userAnswer": json.dumps(["north", "harbour"]),
                        "userResults": ["1", "0"],
                    }
                ],
            },
        }
        question_body = {
            "code": 0,
            "data": {
                "questionInfo": {
                    "questionName": "剑18 Test 4 Listening Part 1",
                    "questionType": "listen",
                    "audioUrl": "https://chuguo-cos.koocdn.com/audio/c18_t4_p1.mp3",
                    "listeningText": "<p>Good morning, welcome to the north harbour desk.</p>",
                    "children": [
                        {
                            "childQuestionCode": "G-EVICT-1",
                            "question": {
                                "stem": "<p>1 Direction: ___</p><p>2 Location: ___</p>",
                                "validation": {"valid_response": {"value": ["north", "harbor"]}},
                            },
                        }
                    ],
                }
            },
        }

        actions: list[dict[str, Any]] = [
            {
                "type": "fetch",
                "url": "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=881122",
                "responseBody": result_body,
            },
            {"type": "advance", "ms": 200},
        ]
        # Evict the 15-entry ring buffer completely with 24 relevant non-pinned API calls
        for idx in range(24):
            actions.append(
                {
                    "type": "fetch",
                    "url": f"/api/question/item/{idx}",
                    "responseBody": {"code": 0, "data": {"noise": idx, "padding": "x" * 128}},
                }
            )
        actions.extend(
            [
                {"type": "checkpoint", "name": "before_late_qdata"},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=12401",
                    "responseBody": question_body,
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_late_qdata"},
            ]
        )

        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12401&test=881122",
            html="<html><head><title>剑18 Test 4 Listening Part 1</title></head><body><h1>剑18 Test 4 Part 1</h1></body></html>",
            enable_mutation_observer=True,
            actions=actions,
        )

        tier3_msgs = [
            m["message"]
            for m in res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict)
            and m["message"].get("event") != "autoCaptureFailed"
            and (m["message"].get("bridge_telemetry") or {}).get("completeness_tier", 0) >= 3
        ]
        assert len(tier3_msgs) >= 1, f"Expected Tier 3 auto-capture after late getQuestionData, got {res['autoCaptureMessages']}"
        payload = tier3_msgs[-1]["payload"]
        ring_urls = [e.get("url", "") for e in payload.get("network_cache", [])]
        pinned_urls = [e.get("url", "") for e in payload.get("pinned_cache", [])]
        assert not any("getTestResultInfoByResultId" in u for u in ring_urls), (
            f"Expected getTestResultInfoByResultId to be evicted from ring buffer: {ring_urls}"
        )
        assert any("getTestResultInfoByResultId" in u for u in pinned_urls), (
            f"Pinned getTestResultInfoByResultId missing after ring eviction: {pinned_urls}"
        )
        assert any("getQuestionData" in u for u in ring_urls + pinned_urls), (
            f"getQuestionData missing from payload: ring={ring_urls}, pinned={pinned_urls}"
        )

    def test_tier2_single_part_keeps_dom_observer_active_until_tier3_title_and_transcript_arrive(
        self,
    ) -> None:
        """Stage 3 Item #3:
        When single-part auto-capture dispatches at Tier 2 (missing transcript/audio & title),
        resultDomObserver MUST remain subscribed until Tier 3 DOM hydration completes and upgrades."""
        result_body = {
            "code": 0,
            "data": {
                "testResultId": 772233,
                "testResultProcessVos": [
                    {
                        "childQuestionCode": "G-TIER2",
                        "userAnswer": json.dumps(["museum", "bridge"]),
                        "userResults": ["1", "1"],
                    }
                ],
            },
        }
        # getQuestionData deliberately lacks audioUrl & listeningText so initial auto-capture is Tier 2
        question_body_no_transcript = {
            "code": 0,
            "data": {
                "questionInfo": {
                    "questionType": "listen",
                    "children": [
                        {
                            "childQuestionCode": "G-TIER2",
                            "question": {
                                "stem": "<p>1 Place: ___</p><p>2 Structure: ___</p>",
                                "validation": {"valid_response": {"value": ["museum", "bridge"]}},
                            },
                        }
                    ],
                }
            },
        }
        hydrated_html = (
            "<html><head><title>剑19 Test 4 Listening Part 1</title></head><body>"
            "<h1>剑19 Test 4 Listening Part 1</h1>"
            '<div class="style_lyric-wrap__abc">'
            "<p>Receptionist: Welcome to the city museum right next to the old stone bridge. "
            "Our guided tours run every hour on the hour from nine in the morning until five in the afternoon, "
            "covering both the maritime gallery and the archaeological wing.</p>"
            "</div>"
            "</body></html>"
        )

        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12409&test=772233",
            html="<html><head><title>新东方在线雅思</title></head><body><div class=\"loading\"></div></body></html>",
            enable_mutation_observer=True,
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=772233",
                    "responseBody": result_body,
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=12409",
                    "responseBody": question_body_no_transcript,
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier2"},
                {"type": "setHtml", "html": hydrated_html, "pageTitle": "剑19 Test 4 Listening Part 1"},
                {"type": "emitMutation"},
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_tier3"},
            ],
        )

        captures = [
            m["message"]
            for m in res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
        ]
        tiers = [(c.get("bridge_telemetry") or {}).get("completeness_tier", 0) for c in captures]
        assert 2 in tiers, f"Expected initial Tier 2 dispatch, got tiers={tiers}"

        cp_tier2 = res["checkpoints"]["after_tier2"]
        assert "result_dom" in (cp_tier2["domObserverStats"] or {}).get("bodySubtreeSubscriberIds", []), (
            f"result_dom observer stopped prematurely after Tier 2! stats={cp_tier2['domObserverStats']}"
        )

        assert 3 in tiers, f"Expected Tier 3 upgrade after DOM title & transcript hydrated, got tiers={tiers}"
        cp_tier3 = res["checkpoints"]["after_tier3"]
        assert "result_dom" not in (cp_tier3["domObserverStats"] or {}).get("bodySubtreeSubscriberIds", []), (
            f"result_dom observer should unsubscribe once Tier 3 is dispatched: stats={cp_tier3['domObserverStats']}"
        )

    def test_media_downloader_singleflight_user_save_retries_after_proactive_transient_failure_and_supports_ogg(
        self, tmp_path: Path
    ) -> None:
        """Stage 3 Item #9:
        1. OggS magic bytes validate as `.ogg` in KoolearnMediaDownloader.detectValidatedExtension.
        2. Single-flight coalescing: a `.userSave` request coalesced onto a failed `.proactivePrefetch`
           (which does 0 retries) MUST still perform its transient retry and succeed.
        3. Allowlist-rejected host records rejectedHostCount without fabricating failedCount."""
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        assert (build_dir / "IELTSWeb.swiftmodule").exists(), "Run swift build first"
        assert (build_dir / "IELTSData.swiftmodule").exists(), "Run swift build first"

        db_path = tmp_path / "media_stage3.db"
        swift_src = tmp_path / "media_stage3_probe.swift"
        exe = tmp_path / "media_stage3_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct MediaStage3Probe {{
    static func main() async throws {{
        // 1. OggS magic bytes detection (with and without hint)
        let oggHeader = Data([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let extWithHint = KoolearnMediaDownloader.detectValidatedExtension(
            data: oggHeader,
            kind: .audio,
            contentType: "audio/ogg",
            url: URL(string: "https://chuguo-cos.koocdn.com/audio/sample.ogg")
        )
        precondition(extWithHint == "ogg", "Expected ogg with hint, got \\(String(describing: extWithHint))")
        let extMagicOnly = KoolearnMediaDownloader.detectValidatedExtension(
            data: oggHeader,
            kind: .audio,
            contentType: nil,
            url: nil
        )
        precondition(extMagicOnly == "ogg", "Expected ogg from magic bytes alone, got \\(String(describing: extMagicOnly))")

        // 2. Single-flight mode upgrade retry when .userSave coalesces onto failed .proactivePrefetch
        let sf = await KoolearnMediaDownloader.verifySingleFlightUserSaveCoalescedRetry()
        precondition(sf.proactiveFailed, "Expected proactivePrefetch to fail without retry")
        precondition(sf.userSaveSucceeded, "Expected coalesced userSave to perform transient retry and succeed")
        precondition(sf.totalAttempts == 2, "Expected exactly 2 transport attempts (1 proactive + 1 userSave retry), got \\(sf.totalAttempts)")

        // 3. Disallowed host increments rejectedHostCount cleanly while failedCount stays 0
        let store = AttachmentStore(databasePath: {json.dumps(str(db_path))})
        let draft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Stage3 Media Host Check",
            practicedDate: "2026-12-07",
            durationMin: 5,
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true)
            ],
            captureFingerprint: "koolearn:listening:stage3-host-check",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=1",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [],
                    questionGroups: [],
                    audioUrl: "https://untrusted.example.org/evil.ogg"
                )
            ]
        )
        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(for: .objectiveTest(draft), attachmentStore: store)
        precondition(outcome.rejectedHostCount == 1, "Expected rejectedHostCount == 1, got \\(outcome.rejectedHostCount)")
        precondition(outcome.failedCount == 0, "Expected failedCount == 0, got \\(outcome.failedCount)")
        print("OK")
    }}
}}
""",
            encoding="utf-8",
        )
        compile_res = subprocess.run(
            [
                "swiftc",
                "-parse-as-library",
                "-I",
                str(build_dir),
                "-L",
                str(build_dir),
                "-lIELTSWeb",
                "-lIELTSData",
                "-lsqlite3",
                "-framework",
                "WebKit",
                "-framework",
                "AppKit",
                "-framework",
                "AVFoundation",
                "-framework",
                "SwiftUI",
                str(swift_src),
                "-o",
                str(exe),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert compile_res.returncode == 0, (
            f"swiftc failed:\nstdout={compile_res.stdout}\nstderr={compile_res.stderr}"
        )
        run_res = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=30)
        assert run_res.returncode == 0 and run_res.stdout.strip() == "OK", (
            f"MediaStage3Probe failed:\nstdout={run_res.stdout}\nstderr={run_res.stderr}"
        )

    def test_bridge_heap_budget_evicts_old_passages_and_purifier_prunes_detached_swipers(
        self,
    ) -> None:
        """Stage 3 Item #10:
        1. Navigating across 15 passages with large (~1.6 MB) JSON payloads enforces the bridge heap budget
           (pinnedPassageCount <= maxPinnedPassages and totalApproxBytes <= maxTotalBytes).
        2. KoolearnPurifier prunes detached Swiper nodes (!el.isConnected) instead of retaining them forever."""
        big_blob = "A" * 800_000  # ~1.6 MB UTF-16 per response
        actions: list[dict[str, Any]] = []
        for idx in range(1, 16):
            actions.append(
                {
                    "type": "pushState",
                    "url": f"https://liuxue.koolearn.com/ielts/listen/result/?id={50000 + idx}&test={70000 + idx}",
                    "html": f"<html><head><title>Passage {idx}</title></head><body><h1>Passage {idx}</h1></body></html>",
                    "pageTitle": f"Passage {idx}",
                }
            )
            actions.append(
                {
                    "type": "fetch",
                    "url": f"/chuguoapi/ielts/question/getQuestionData?id={50000 + idx}",
                    "responseBody": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "questionName": f"Passage {idx}",
                                "listeningText": big_blob,
                            }
                        },
                    },
                }
            )
        actions.append({"type": "checkpoint", "name": "after_15_passages"})
        actions.append({"type": "pruneMemoryCaches"})
        actions.append({"type": "checkpoint", "name": "after_prune"})

        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=50000&test=70000",
            enable_mutation_observer=True,
            actions=actions,
        )
        stats = res["checkpoints"]["after_15_passages"]["cacheStats"]
        assert stats is not None
        assert stats["pinnedPassageCount"] <= stats["maxPinnedPassages"], (
            f"Pinned passages exceeded cap: {stats}"
        )
        assert stats["totalApproxBytes"] <= stats["maxTotalBytes"], (
            f"Bridge heap cache exceeded cap: {stats}"
        )

        pruned = res["checkpoints"]["after_prune"]["cacheStats"]
        assert pruned["pinnedPassageCount"] <= 1, f"pruneMemoryCaches should retain only active passage: {pruned}"

        # Verify KoolearnPurifier detached Swiper pruning in Node using the real observerScript from KoolearnPurifier.swift
        purifier_swift = (REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnPurifier.swift").read_text(encoding="utf-8")
        marker_start = purifier_swift.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        raw_start = purifier_swift.index('"""\n', marker_start) + 4
        raw_end = purifier_swift.index('\n        """', raw_start)
        observer_template = purifier_swift[raw_start:raw_end]
        observer_js = observer_template.replace("__INITIAL_ENABLED__", "true")

        purifier_probe = r"""
const vm = require("vm");
const scriptSource = process.argv[1];
let currentHref = "https://liuxue.koolearn.com/ielts/practice/listen/";
const subscribers = new Map();
let stopCalls = 0;
const swipers = [
  {
    nodeType: 1,
    tagName: "DIV",
    className: "swiper-container",
    isConnected: true,
    swiper: { autoplay: { stop() { stopCalls += 1; } } },
    attributes: {},
    setAttribute(k, v) { this.attributes[k] = v; },
    removeAttribute(k) { delete this.attributes[k]; },
    getAttribute(k) { return this.attributes[k] || null; },
    closest() { return null; },
    querySelectorAll() { return []; },
    matches() { return false; },
  },
];
const bodyNode = {
  nodeType: 1,
  tagName: "BODY",
  isConnected: true,
  querySelectorAll(sel) {
    if (String(sel).includes("swiper")) return swipers.filter((s) => s.isConnected);
    return [];
  },
  querySelector() { return null; },
};
const sandbox = {
  URL,
  console,
  setTimeout: (fn) => { fn(); return 1; },
  clearTimeout: () => {},
  requestAnimationFrame: (fn) => { fn(); return 1; },
  cancelAnimationFrame: () => {},
  location: {
    get href() { return currentHref; },
    hostname: "liuxue.koolearn.com",
    get pathname() { return new URL(currentHref).pathname; },
  },
  history: {
    pushState(_s, _t, u) { currentHref = new URL(u, currentHref).href; },
    replaceState(_s, _t, u) { currentHref = new URL(u, currentHref).href; },
  },
  document: {
    readyState: "complete",
    documentElement: {
      classList: {
        _s: new Set(["ielts-wb-pure"]),
        contains(c) { return this._s.has(c); },
        add(c) { this._s.add(c); },
        remove(c) { this._s.delete(c); },
        toggle(c, force) {
          if (force === undefined) {
            if (this._s.has(c)) this._s.delete(c); else this._s.add(c);
          } else if (force) {
            this._s.add(c);
          } else {
            this._s.delete(c);
          }
        },
      },
    },
    body: bodyNode,
    querySelectorAll(sel) { return bodyNode.querySelectorAll(sel); },
    querySelector() { return null; },
    addEventListener() {},
  },
  __ieltsWorkbenchDomObserver: {
    subscribeBodySubtree(id, cb) { subscribers.set(id, cb); },
    unsubscribeBodySubtree(id) { subscribers.delete(id); },
  },
  addEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(scriptSource, sandbox);

const beforeDetach = sandbox.__ieltsWbPurifierStats.pausedSwipersCount;
// Simulate SPA route unmounting the Swiper DOM node
swipers[0].isConnected = false;
sandbox.__ieltsWorkbenchPrunePurifierCaches();
const afterPrune = sandbox.__ieltsWbPurifierStats.pausedSwipersCount;
process.stdout.write(JSON.stringify({
  stopCalls,
  beforeDetach,
  afterPrune,
  subscribedPurifier: subscribers.has("purifier"),
}));
"""
        node_res = subprocess.run(
            ["node", "-e", purifier_probe, observer_js],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert node_res.returncode == 0, f"Purifier probe failed:\nstdout={node_res.stdout}\nstderr={node_res.stderr}"
        purifier_out = json.loads(node_res.stdout)
        assert purifier_out["subscribedPurifier"] is True
        assert purifier_out["stopCalls"] >= 1
        assert purifier_out["beforeDetach"] == 1
        assert purifier_out["afterPrune"] == 0, f"Detached swiper was not pruned: {purifier_out}"

    def test_dom_only_ssr_readiness_hint_covers_option_wrappers_and_writing_report_selectors(
        self,
    ) -> None:
        """Verifier #80 Item #1:
        DOM-only SSR result routes using [class*="question-wrap"][data-qnum] / [class*="choice-item"][data-qnum]
        and Writing reports using .writing-prompt + [class*="answer"] [class*="text-box"] MUST pass
        hasQuickStructuredDomReadinessHint() and auto-capture without network APIs."""
        # 1. DOM-only MCQ/TFNG objective result using [class*="question-wrap"][data-qnum] (10 rows with correct_answer)
        option_rows_html = "".join(
            f'<div class="style_question-wrap__abc" data-qnum="{i}">'
            '<span class="style_selected__1">A</span>'
            '<span class="style_right-answer__2">A</span>'
            "</div>"
            for i in range(1, 11)
        )
        obj_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=9901&test=990101",
            html=f"<html><head><title>剑19 Test 1 Passage 1</title></head><body>{option_rows_html}</body></html>",
            initial_ready_state="loading",
            enable_mutation_observer=True,
            actions=[
                {"type": "domContentLoaded"},
                {"type": "advance", "ms": 1200},
            ],
        )
        obj_captures = [
            m["message"]
            for m in obj_res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
        ]
        assert len(obj_captures) == 1, f"Expected DOM-only question-wrap auto-capture, got {obj_res['autoCaptureMessages']}"
        assert len(obj_captures[0]["payload"]["dom"]["question_rows"]) == 10

        # 2. DOM-only Writing report using [class*="write"] [class*="stem"] + [class*="answer"] [class*="text-box"]
        write_html = (
            "<html><head><title>剑19 Test 1 Writing Task 2</title></head><body>"
            '<div class="write-panel"><div class="stem-box">Discuss both views on urban public parks.</div></div>'
            '<div class="answer-panel"><div class="text-box"><p>Urban parks provide vital green space for residents.</p></div></div>'
            "</body></html>"
        )
        write_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/report/990202",
            html=write_html,
            initial_ready_state="loading",
            enable_mutation_observer=True,
            actions=[
                {"type": "domContentLoaded"},
                {"type": "advance", "ms": 1200},
            ],
        )
        write_captures = [
            m["message"]
            for m in write_res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
        ]
        assert len(write_captures) == 1, f"Expected DOM-only writing report auto-capture, got {write_res['autoCaptureMessages']}"
        assert "990202" in write_captures[0]["source_fingerprint"]

    def test_bridge_exception_in_attempt_auto_capture_and_post_message_emits_auto_capture_failed(
        self,
    ) -> None:
        """Unexpected JS exceptions in attemptAutoCapture() or postAutoCaptureMessage() MUST emit
        autoCaptureFailed('bridge_exception') with diagnostics.js_errors >= 1 instead of silently dying."""
        # 1. Hostile DOM node throwing during extractDom() inside attemptAutoCapture()
        dom_err_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99101",
            html="<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Result</div></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99101",
                    "responseBody": {"code": 0, "data": [{"childQuestionCode": "q27", "userAnswer": ["A"]}]},
                },
                {"type": "injectHostileHeadingNode", "message": "hostile DOM node getter exploded"},
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_dom_exception"},
            ],
        )
        assert dom_err_res["checkpoints"]["after_dom_exception"]["failureCount"] == 1
        ev = dom_err_res["autoCaptureFailureMessages"][0]["message"]
        assert ev["event"] == "autoCaptureFailed"
        assert ev["reason"] == "bridge_exception"
        assert ev["pageKind"] == "reading_result"
        assert "hostile DOM node getter exploded" in ev.get("detail", "")
        assert (ev.get("diagnostics") or {}).get("js_errors", 0) >= 1

        # 2. WebKit IPC postMessage failure on capture envelope rolls back tier lock & emits bridge_exception
        ipc_err_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99102",
            html="<html><head><title>剑16 Test 2 Passage 3</title></head><body><h1>剑16 Test 2 Passage 3</h1></body></html>",
            actions=[
                {"type": "setFailCapturePostMessage", "enabled": True},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99102",
                    "responseBody": {"code": 0, "data": [{"childQuestionCode": "q27", "userAnswer": ["A"]}]},
                },
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_ipc_failure"},
                # Once IPC recovers, manual retry dispatches cleanly
                {"type": "setFailCapturePostMessage", "enabled": False},
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_ipc_recovery"},
            ],
        )
        assert ipc_err_res["checkpoints"]["after_ipc_failure"]["captureCount"] == 0
        assert ipc_err_res["checkpoints"]["after_ipc_failure"]["failureCount"] == 1
        ipc_ev = ipc_err_res["autoCaptureFailureMessages"][0]["message"]
        assert ipc_ev["reason"] == "bridge_exception"
        assert ipc_ev["detail"] == "postMessage_failed"
        assert ipc_err_res["checkpoints"]["after_ipc_recovery"]["captureCount"] == 1

        # 3. Unexpected exception inside handleRouteChange() on /result does not crash pushState
        #    and emits autoCaptureFailed('bridge_exception') immediately
        route_err_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=99103",
            html="<html><head><title>答题结果</title></head><body><div>End</div></body></html>",
            actions=[
                {"type": "failNextSetTimeout", "message": "route timer scheduler fault"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4222&test=99103&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Result</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_route_exception"},
            ],
        )
        assert route_err_res["checkpoints"]["after_route_exception"]["failureCount"] == 1
        route_ev = route_err_res["autoCaptureFailureMessages"][0]["message"]
        assert route_ev["reason"] == "bridge_exception"
        assert "route timer scheduler fault" in route_ev.get("detail", "")
        assert (route_ev.get("diagnostics") or {}).get("js_errors", 0) >= 1

    def test_result_route_watchdog_arms_when_body_missing_and_prune_preserves_end_result(
        self,
    ) -> None:
        """Bounded 10s result-route watchdog MUST always arm on result routes even if document.body
        was null on tick 1 or MutationObserver is unavailable, and pruneMemoryCaches() MUST preserve
        the active result entry fetched on /end."""
        # 1. MutationObserver enabled, document.body === null on tick 1 and never mounts -> readiness_timeout at 10s
        no_body_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99201",
            html="<html><head><title>加载中</title></head><body></body></html>",
            initial_body_null=True,
            enable_mutation_observer=True,
            actions=[
                {"type": "advance", "ms": 9500},
                {"type": "checkpoint", "name": "before_10s"},
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_10s"},
            ],
        )
        assert no_body_res["checkpoints"]["before_10s"]["failureCount"] == 0
        assert no_body_res["checkpoints"]["after_10s"]["failureCount"] == 1
        assert no_body_res["autoCaptureFailureMessages"][0]["message"]["reason"] == "readiness_timeout"

        # 2. document.body === null initially, then mounts before DOMContentLoaded -> attaches observer & emits dom_observer_timeout
        late_body_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99202",
            html="<html><head><title>加载中</title></head><body><div>Empty skeleton</div></body></html>",
            initial_ready_state="loading",
            initial_body_null=True,
            enable_mutation_observer=True,
            actions=[
                {"type": "domContentLoaded", "mountBody": True},
                {"type": "advance", "ms": 10500},
                {"type": "checkpoint", "name": "after_late_body_10s"},
            ],
        )
        assert late_body_res["checkpoints"]["after_late_body_10s"]["failureCount"] == 1
        assert late_body_res["autoCaptureFailureMessages"][0]["message"]["reason"] == "dom_observer_timeout"

        # 3. pruneMemoryCaches() on /result?id=4221&test=90001012 preserves /end result fetched under read:result:90001012
        #    while evicting unrelated earlier passage read:4220
        prune_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            html="<html><head><title>剑16 Test 2 Passage 1</title></head><body><div>P1</div></body></html>",
            actions=[
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4220",
                    "responseBody": {
                        "code": 0,
                        "data": {"questionInfo": {"id": 4220, "ieltsName": "剑16 Test 2 Passage 1", "stem": "<p>P1</p>"}},
                    },
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?test=90001012",
                    "html": "<html><head><title>答题结果</title></head><body><div>End</div></body></html>",
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001012",
                    "responseBody": {"code": 0, "data": [{"childQuestionCode": "q14", "userAnswer": ["D"]}]},
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4221&test=90001012&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 2</title></head><body><div>Result P2</div></body></html>",
                },
                {"type": "pruneMemoryCaches"},
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_prune_and_capture"},
            ],
        )
        assert prune_res["checkpoints"]["after_prune_and_capture"]["captureCount"] == 1
        captured_payload = prune_res["autoCaptureMessages"][0]["message"]["payload"]
        all_urls = [e["url"] for e in captured_payload["network_cache"]] + [
            e["url"] for e in captured_payload["pinned_cache"]
        ]
        assert any("testResultId=90001012" in u for u in all_urls)
        assert not any("getQuestionData?id=4220" in u for u in all_urls)

    def test_ssr_next_data_result_readiness_without_post_nav_xhr_and_swift_host_sync_contract(
        self, tmp_path: Path
    ) -> None:
        """Cold-load SSR /ielts/read/result with __NEXT_DATA__ question + result data (and ZERO XHRs)
        MUST auto-capture cleanly and parse into a full structured ObjectiveTest draft in Swift,
        while question-only __NEXT_DATA__ stays silent; Swift KoolearnWebController host route sync
        classifies Koolearn result routes accurately."""
        ssr_children = [
            {
                "serialNumber": f"c16_t2_p3_q{q}",
                "questionType": "reading_tfng",
                "question": {
                    "stem": f"<p>{q} Statement about civic plazas.</p>",
                    "validation": {"valid_response": {"value": ["TRUE"]}},
                },
            }
            for q in range(27, 41)
        ]
        ssr_results = [
            {
                "childQuestionCode": f"c16_t2_p3_q{q}",
                "userAnswer": ["TRUE"],
                "userResults": ["1"],
            }
            for q in range(27, 41)
        ]
        ssr_next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4222", "test": "90001003"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": 4222,
                        "category": "read",
                        "ieltsName": "剑16 Test 2 Passage 3",
                        "questionName": "Passage 3",
                        "stem": "<p>" + ("Designing Resilient Civic Plazas synthetic passage content. " * 15) + "</p>",
                        "questionIndex": [{"displayName": str(q)} for q in range(27, 41)],
                        "question": {"children": ssr_children},
                    },
                    "testResultInfo": {
                        "testResultId": 90001003,
                        "testResultProcessVos": ssr_results,
                    },
                }
            },
        }
        ssr_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order",
            html="<html><head><title>答题结果</title></head><body><div>SSR Shell</div></body></html>",
            next_data=ssr_next_data,
            initial_ready_state="loading",
            actions=[
                {"type": "domContentLoaded"},
                {"type": "advance", "ms": 1200},
            ],
        )
        captures = [
            m["message"]
            for m in ssr_res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
        ]
        assert len(captures) == 1, f"Expected SSR __NEXT_DATA__ result auto-capture, got {ssr_res['autoCaptureMessages']}"
        cap = captures[0]
        assert cap["source_fingerprint"] == "koolearn:reading:result:90001003"
        assert any(
            "getTestResultInfoByResultId" in e["url"] for e in cap["payload"]["pinned_cache"]
        ), "Expected SSR result entry surfaced in pinned_cache"

        # Negative check: question-only __NEXT_DATA__ (without result payload or >=10 DOM rows) must NOT misfire
        q_only_next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4222", "test": "90001019"},
            "props": {
                "pageProps": {
                    "question": ssr_next_data["props"]["pageProps"]["question"],
                }
            },
        }
        q_only_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001019",
            html="<html><head><title>答题结果</title></head><body><div>Loading results...</div></body></html>",
            next_data=q_only_next_data,
            actions=[{"type": "advance", "ms": 2500}],
        )
        q_only_captures = [
            m["message"]
            for m in q_only_res["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
        ]
        assert q_only_captures == []

        # Swift end-to-end verification: parse SSR payload via real KoolearnCaptureParser & verify
        # KoolearnWebController.isAutoCaptureResultURL + AutoCaptureFailureEvent(detail:)
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        if (build_dir / "IELTSWeb.swiftmodule").exists():
            payload_path = tmp_path / "ssr_payload.json"
            payload_path.write_text(json.dumps(cap["payload"], ensure_ascii=False), encoding="utf-8")
            swift_src = tmp_path / "ssr_and_host_sync_probe.swift"
            exe = tmp_path / "ssr_and_host_sync_probe"
            swift_src.write_text(
                f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct SsrAndHostSyncProbe {{
    @MainActor
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(payload_path))}))
        let draft = try KoolearnCaptureParser.parse(payloadData: data)
        guard case .objectiveTest(let obj) = draft else {{
            fatalError("Expected structured objectiveTest from SSR __NEXT_DATA__ payload")
        }}
        precondition(obj.skill == .reading, "Expected reading skill")
        precondition(obj.items.count == 14, "Expected 14 items for C16 T2 P3, got \\(obj.items.count)")
        precondition(obj.testName.contains("Passage 3"), "Unexpected title: \\(obj.testName)")

        let positiveUrls = [
            "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order",
            "https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            "https://liuxue.koolearn.com/ielts/write/report/8812",
            "https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
        ]
        for raw in positiveUrls {{
            precondition(KoolearnWebController.isAutoCaptureResultURL(URL(string: raw)), "Expected result URL: \\(raw)")
        }}
        let negativeUrls = [
            "https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=90001003",
            "https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
            "https://liuxue.koolearn.com/ielts/read/answer/?id=4222",
            "https://liuxue.koolearn.com/ielts/practice/read/",
            "https://login.koolearn.com/sso/login",
        ]
        for raw in negativeUrls {{
            precondition(!KoolearnWebController.isAutoCaptureResultURL(URL(string: raw)), "Expected non-result URL: \\(raw)")
        }}

        let ctrl = KoolearnWebController()
        var received: AutoCaptureFailureEvent?
        ctrl.onAutoCaptureFailed = {{ received = $0 }}
        ctrl.receiveAutoCaptureMessage([
            "event": "autoCaptureFailed",
            "reason": "bridge_exception",
            "url": "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003",
            "pageKind": "reading_result",
            "fingerprint": "",
            "retries": 0,
            "trigger_source": "host_route_sync",
            "detail": "hostile DOM node",
            "diagnostics": ["js_errors": 1],
        ])
        precondition(received?.reason == "bridge_exception", "Expected bridge_exception")
        precondition(received?.detail == "hostile DOM node", "Expected detail preserved")
        precondition(received?.triggerSource == "host_route_sync", "Expected host_route_sync")
        print("OK")
    }}
}}
""",
                encoding="utf-8",
            )
            comp = subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    "-I",
                    str(build_dir),
                    "-L",
                    str(build_dir),
                    "-lIELTSWeb",
                    "-lIELTSData",
                    "-lsqlite3",
                    "-framework",
                    "WebKit",
                    "-framework",
                    "AppKit",
                    "-framework",
                    "AVFoundation",
                    "-framework",
                    "SwiftUI",
                    str(swift_src),
                    "-o",
                    str(exe),
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                timeout=60,
            )
            assert comp.returncode == 0, f"swiftc probe failed:\n{comp.stderr}"
            run = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=30)
            assert run.returncode == 0 and run.stdout.strip() == "OK", (
                f"Swift SSR/host-sync probe failed:\nstdout={run.stdout}\nstderr={run.stderr}"
            )
