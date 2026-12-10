from __future__ import annotations

import json
import re
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
PURIFIER_SWIFT = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnPurifier.swift"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

SPEAKING_TIMELINE_HARNESS = r"""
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
  const attrRegex = /([a-zA-Z0-9_-]+)\s*=\s*["']([^"']*)["']/g;
  let am;
  while ((am = attrRegex.exec(attrsRaw || "")) !== null) {
    attrs[am[1].toLowerCase()] = am[2];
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

function MockAudio(src) {
  this._src = src ? String(src) : "";
  this.currentSrc = this._src;
}
MockAudio.prototype = Object.create(MockHTMLMediaElement.prototype);
MockAudio.prototype.constructor = MockAudio;

function extractElements(markup) {
  const src = String(markup || "");
  const tokenRegex = /<(\/?)(h1|h2|h3|div|section|article|span|p|li|header|main|textarea|audio|source|img|script)\b([^>]*)>/gi;
  const voidTags = new Set(["SOURCE", "IMG"]);
  const nodes = [];
  const stack = [];
  let match;
  while ((match = tokenRegex.exec(src)) !== null) {
    const isClosing = match[1] === "/";
    const tagName = match[2].toUpperCase();
    if (!isClosing) {
      const attrsRaw = match[3] || "";
      const { attrs, dataset } = parseAttrs(attrsRaw);
      const parent = stack.length > 0 ? stack[stack.length - 1].node : null;
      const node = tagName === "AUDIO" ? Object.create(MockHTMLMediaElement.prototype) : {};
      Object.assign(node, {
        nodeType: 1,
        tagName,
        className: attrs["class"] || "",
        id: attrs["id"] || "",
        type: attrs["type"] || "",
        alt: attrs["alt"] || "",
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
      });
      if (tagName === "AUDIO") {
        node._src = attrs["src"] || "";
        node.currentSrc = attrs["src"] || "";
      } else {
        node.src = attrs["src"] || "";
      }
      nodes.push(node);
      if (!voidTags.has(tagName) && !/\/\s*$/.test(attrsRaw)) {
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
    if (url !== undefined && url !== null) updateLocation(url);
  }
  replaceState(state, title, url) {
    this.state = state;
    if (url !== undefined && url !== null) updateLocation(url);
  }
}

const historyObj = new History();

const startMs = typeof config.startMs === "number" ? config.startMs : 1796700000000;
let nowMs = startMs;
let nextTimerId = 1;
const activeTimers = new Map();

function virtualSetTimeout(fn, delay, ...args) {
  const id = nextTimerId++;
  const normalizedDelay = Math.max(0, Number(delay) || 0);
  activeTimers.set(id, { id, fn, args, runAt: nowMs + normalizedDelay });
  return id;
}
function virtualClearTimeout(id) {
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
    activeTimers.delete(earliest.id);
    if (typeof earliest.fn === "function") {
      earliest.fn(...earliest.args);
    }
    await flushMicrotasks();
  }
}

const responseQueues = new Map();
const lastResponseByUrl = new Map();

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
  const resp = new Response(bodyTextOut, {
    status: spec.status || 200,
    headers: { "content-type": contentType },
  });
  Object.defineProperty(resp, "url", { value: absUrl });
  return Promise.resolve(resp);
}

const postedAutoCaptures = [];
const postedMediaDiscovered = [];
const resourceEntries = Array.isArray(config.resourceEntries) ? config.resourceEntries.slice() : [];

const context = {
  console,
  URL,
  URLSearchParams,
  Response,
  Date: VirtualDate,
  Math,
  JSON,
  Set,
  Map,
  Array,
  Object,
  String,
  Number,
  Boolean,
  RegExp,
  Promise,
  Error,
  TypeError,
  parseInt,
  parseFloat,
  isNaN,
  isFinite,
  decodeURIComponent,
  encodeURIComponent,
  setTimeout: virtualSetTimeout,
  clearTimeout: virtualClearTimeout,
  HTMLMediaElement: MockHTMLMediaElement,
  Audio: MockAudio,
  performance: {
    now: () => nowMs - startMs,
    getEntriesByType: (t) => (t === "resource" ? resourceEntries : []),
  },
  document: documentObj,
  location: locationObj,
  history: historyObj,
  fetch: hostFetch,
  webkit: {
    messageHandlers: {
      ieltsWorkbenchAutoCapture: {
        postMessage(msg) {
          const parsed = typeof msg === "string" ? JSON.parse(msg) : msg;
          postedAutoCaptures.push({ atMs: nowMs - startMs, message: parsed });
        },
      },
      ieltsWorkbenchMediaDiscovered: {
        postMessage(msg) {
          const parsed = typeof msg === "string" ? JSON.parse(msg) : msg;
          postedMediaDiscovered.push({ atMs: nowMs - startMs, message: parsed });
        },
      },
    },
  },
};
if (config.nextData !== undefined) {
  context.__NEXT_DATA__ = config.nextData;
}
context.window = context;
context.self = context;
context.globalThis = context;
context.addEventListener = (type, fn) => addListener(windowListeners, type, fn);
context.removeEventListener = (type, fn) => removeListener(windowListeners, type, fn);

vm.createContext(context);
const bridgeSource = fs.readFileSync(bridgePath, "utf8");
vm.runInContext(bridgeSource, context, { filename: "KoolearnCaptureBridge.js" });

(async () => {
  await flushMicrotasks();
  const captures = {};
  const steps = config.steps || [];

  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i];
    if (step.type === "fetch") {
      enqueueResponse({
        url: step.url,
        status: step.status || 200,
        contentType: step.contentType || "application/json",
        responseBody: step.responseBody,
      });
      const init = { method: step.method || "GET" };
      if (step.requestBody !== undefined) {
        init.body = typeof step.requestBody === "string" ? step.requestBody : JSON.stringify(step.requestBody);
      }
      await context.fetch(step.url, init);
      await flushMicrotasks();
    } else if (step.type === "replaceState") {
      context.history.replaceState(step.state || null, "", step.url);
      await flushMicrotasks();
    } else if (step.type === "pushState") {
      if (step.html !== undefined) applyHtml(step.html, step.pageTitle);
      if (step.nextData !== undefined) context.__NEXT_DATA__ = step.nextData;
      context.history.pushState(step.state || null, "", step.url);
      await flushMicrotasks();
    } else if (step.type === "setHtml") {
      applyHtml(step.html, step.pageTitle);
      if (step.nextData !== undefined) context.__NEXT_DATA__ = step.nextData;
      await flushMicrotasks();
    } else if (step.type === "advance") {
      await advanceClock(step.ms || 0);
    } else if (step.type === "setClock") {
      nowMs = Number(step.ms);
    } else if (step.type === "playAudioSelector") {
      const node = documentObj.querySelector(step.selector);
      if (node && typeof node.play === "function") {
        await node.play();
      }
    } else if (step.type === "newAudio") {
      const a = new context.Audio(step.url);
      if (step.play && typeof a.play === "function") {
        await a.play();
      }
    } else if (step.type === "capture") {
      captures[step.name || `cap_${i}`] = context.__ieltsWorkbenchBridge.capture();
    } else if (step.type === "ack") {
      context.__ieltsWorkbenchBridge.notifyAutoCaptureResult(step.fingerprint, step.status || "accepted");
    }
  }

  process.stdout.write(
    JSON.stringify({
      autoCaptures: postedAutoCaptures,
      mediaDiscovered: postedMediaDiscovered,
      captures,
      cachedUrls: context.__ieltsWorkbenchBridge.getCachedResponses().map((e) => e.url),
      pinnedUrls: context.__ieltsWorkbenchBridge.getPinnedResponses().map((e) => e.url),
      finalUrl: locationObj.href,
    })
  );
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
"""


def run_speaking_timeline(config: dict[str, Any]) -> dict[str, Any]:
    payload = dict(config)
    payload["bridgePath"] = str(BRIDGE_JS)
    proc = subprocess.run(
        ["node", "-e", SPEAKING_TIMELINE_HARNESS],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        check=True,
        timeout=15,
    )
    return json.loads(proc.stdout)


def local_ymd_from_ms(epoch_ms: int) -> str:
    return datetime.fromtimestamp(epoch_ms / 1000.0).strftime("%Y-%m-%d")


def _cam16_part1_question_data() -> dict[str, Any]:
    fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_cam16_part1_answer.json").read_text("utf-8"))
    return fixture["pinned_cache"][0]["body"]


def _cam16_part1_next_data(tab: str = "highScore") -> dict[str, Any]:
    fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_cam16_part1_my_records.json").read_text("utf-8"))
    return {
        "page": "/ielts/speak/[id]",
        "query": {"id": "4179.html", "tab": tab},
        "props": {
            "pageProps": {
                "questionName": "Work or study",
                "type": "part1",
                "questionTreeType": 1,
                "questionInfoList": [
                    {
                        "questionInfo": {
                            "id": item["id"],
                            "labelId": item["labelId"],
                            "type": item["type"],
                            "parentQuestionCode": item["parentQuestionCode"],
                            "serialNumber": item["serialNumber"],
                            "ieltsName": item["ieltsName"],
                            "questionName": item["questionName"],
                            "questionType": item["questionType"],
                            "questionIndex": item["questionIndex"],
                            "question": {
                                "stem": item["question"]["stem"],
                                "listenUrl": item["question"]["listenUrl"],
                                "listen_text": item["question"]["listen_text"],
                                "model_answer_url": f"https://example.invalid/chuguo/ielts/sample_{idx}.mp3",
                                "recording_time": item["question"]["recording_time"],
                            },
                        },
                        "freeQuestion": True,
                    }
                    for idx, item in enumerate(fixture["dom"]["next_data_speaking_list"], start=1)
                ],
            }
        },
    }


class TestSpeakingBridgeCapture:
    def test_recording_wall_blocklist_unblocks_studentlist_and_getanswer_only(self) -> None:
        base_ms = 1796700000000
        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my",
                "startMs": base_ms,
                "nextData": _cam16_part1_next_data("my"),
                "steps": [
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/list?childQuestionCode=ielts--c16_ky_t1_p1__1",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "resultList": [
                                    {
                                        "recordingUrl": "https://example.invalid/recording-wall/stranger_1.mp3",
                                        "userType": 0,
                                    }
                                ]
                            },
                        },
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/play?id=1",
                        "responseBody": {"status": 0},
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/support?id=1",
                        "responseBody": {"status": 0},
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/report?id=1",
                        "responseBody": {"status": 0},
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/upperWall?id=1",
                        "responseBody": {"status": 0},
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/studentList?labelId=1081&parentQuestionCode=ielts--c16_ky_t1_p1&childQuestionCode=ielts--c16_ky_t1_p1__1&pageSize=20&pageNo=1",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "totalCount": 1,
                                "resultList": [
                                    {
                                        "id": 70011,
                                        "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                                        "recordingTime": 30020,
                                        "createTimeNum": base_ms,
                                        "userType": 0,
                                    }
                                ],
                            },
                        },
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/getAnswerByResultId?resultId=998877",
                        "responseBody": {
                            "status": 0,
                            "data": [
                                {
                                    "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                                    "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                                }
                            ],
                        },
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )

        cached = [u.lower() for u in result["cachedUrls"]]
        assert any("recordingwall/studentlist" in u for u in cached)
        assert any("recordingwall/getanswerbyresultid" in u for u in cached)
        for blocked in (
            "recordingwall/list",
            "recordingwall/play",
            "recordingwall/support",
            "recordingwall/report",
            "recordingwall/upperwall",
        ):
            assert not any(blocked in u for u in cached), f"{blocked} must remain ignored"

    def test_incremental_q1_to_q4_and_rerecord_with_query_only_replacestate(self) -> None:
        base_ms = 1796700000000
        expected_fp = f"koolearn:speaking:q:4179:{local_ymd_from_ms(base_ms)}"
        q_data = _cam16_part1_question_data()

        def submit_step(q_idx: int, rec_url: str, test_result_id: int | None = None) -> dict[str, Any]:
            req: dict[str, Any] = {
                "labelId": 1081,
                "timeConsuming": 30000,
                "parentQuestionCode": "ielts--c16_ky_t1_p1",
                "childQuestionCode": f"ielts--c16_ky_t1_p1__{q_idx}",
                "recordingUrl": rec_url,
                "recordingTimeConsuming": 28000,
                "from": "oral_answer",
            }
            if test_result_id is not None:
                req["testResultId"] = test_result_id
            return {
                "type": "fetch",
                "method": "POST",
                "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                "requestBody": req,
                "responseBody": {"status": 0, "data": 998877},
            }

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
                "startMs": base_ms,
                "pageTitle": "剑16 Test 1 Part 1",
                "steps": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4179",
                        "responseBody": q_data,
                    },
                    {"type": "advance", "ms": 1200},
                    # Failed submit (status=1) and blob URL must NOT trigger capture
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": "blob:https://liuxue.koolearn.com/local-1",
                        },
                        "responseBody": {"status": 0, "data": 998877},
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_failed.mp3",
                        },
                        "responseBody": {"status": 1, "message": "error"},
                    },
                    {"type": "advance", "ms": 1200},
                    # Q1 upload immediately followed by React history.replaceState(?test=998877)
                    submit_step(1, "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3"),
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877"},
                    {"type": "advance", "ms": 1000},
                    # Switch to Q2 via replaceState, upload Q2
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=2"},
                    submit_step(2, "https://example.invalid/speaking/recordings/ieltsRecord_1796700050000.mp3", 998877),
                    {"type": "advance", "ms": 1000},
                    # Switch to Q3 & Q4
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=3"},
                    submit_step(3, "https://example.invalid/speaking/recordings/ieltsRecord_1796700105000.mp3", 998877),
                    {"type": "advance", "ms": 1000},
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=4"},
                    submit_step(4, "https://example.invalid/speaking/recordings/ieltsRecord_1796700180000.mp3", 998877),
                    {"type": "advance", "ms": 1000},
                    # Re-record Q1 with a new audio URL -> MUST bypass tier-3 dedup via speakingRecordingSig!
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=1"},
                    submit_step(1, "https://example.invalid/speaking/recordings/ieltsRecord_1796700255000.mp3", 998877),
                    {"type": "advance", "ms": 1000},
                ],
            }
        )

        # Exactly 5 auto-captures: Q1, Q2, Q3, Q4, and Q1 re-record (zero premature flushes on replaceState)
        assert len(result["autoCaptures"]) == 5
        for idx, item in enumerate(result["autoCaptures"]):
            msg = item["message"]
            assert msg["source_fingerprint"] == expected_fp, f"dispatch {idx} fingerprint mismatch"
            assert msg["bridge_telemetry"]["trigger_source"] == "network:speaking_submit"

        # After Q1 upload + replaceState, capture #1 already saw the updated URL with ?test=998877
        assert "test=998877" in result["autoCaptures"][0]["message"]["payload"]["source_url"]

        # Verify all 4 childQuestionCode submit slots + getQuestionData are preserved on the final dispatch
        final_payload = result["autoCaptures"][-1]["message"]["payload"]
        all_entries = final_payload["pinned_cache"] + final_payload["network_cache"]
        submitted_by_code: dict[str, str] = {}
        for entry in all_entries:
            if "submitoralanswer" in entry["url"].lower() and entry.get("body", {}).get("status") == 0:
                req = entry.get("request_body") or {}
                rec = req.get("recordingUrl", "")
                if rec.startswith("https://"):
                    submitted_by_code[req["childQuestionCode"]] = rec

        assert set(submitted_by_code.keys()) == {
            "ielts--c16_ky_t1_p1__1",
            "ielts--c16_ky_t1_p1__2",
            "ielts--c16_ky_t1_p1__3",
            "ielts--c16_ky_t1_p1__4",
        }
        assert submitted_by_code["ielts--c16_ky_t1_p1__1"].endswith("ieltsRecord_1796700255000.mp3")

    def test_unified_fingerprint_across_answer_my_tab_and_revisit_days_later(self) -> None:
        rec_ms = 1796700000000
        expected_fp = f"koolearn:speaking:q:4179:{local_ymd_from_ms(rec_ms)}"
        three_days_later_ms = rec_ms + 3 * 86400 * 1000

        # 1. Revisiting /ielts/speak/4179.html?tab=my 3 days later -> MUST resolve to original recording date!
        my_tab_res = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html",
                "startMs": three_days_later_ms,
                "nextData": _cam16_part1_next_data("highScore"),
                "steps": [
                    {"type": "replaceState", "url": "/ielts/speak/4179.html?tab=my"},
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/studentList?labelId=1081&parentQuestionCode=ielts--c16_ky_t1_p1&childQuestionCode=ielts--c16_ky_t1_p1__1&pageSize=20&pageNo=1",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "totalCount": 1,
                                "resultList": [
                                    {
                                        "id": 70011,
                                        "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                                        "recordingTime": 30020,
                                        "createTimeNum": rec_ms,
                                        "userType": 0,
                                    }
                                ],
                            },
                        },
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )
        assert len(my_tab_res["autoCaptures"]) == 1
        assert my_tab_res["autoCaptures"][0]["message"]["source_fingerprint"] == expected_fp
        assert my_tab_res["autoCaptures"][0]["message"]["bridge_telemetry"]["trigger_source"] == "network:speaking_my_record"
        # Verify dom.next_data_speaking_list was compacted with listenUrl arrays intact
        speaking_list = my_tab_res["autoCaptures"][0]["message"]["payload"]["dom"]["next_data_speaking_list"]
        assert isinstance(speaking_list, list) and len(speaking_list) == 4
        assert speaking_list[0]["question"]["listenUrl"] == [
            "https://example.invalid/speaking/prompts/p1_q1.mp3"
        ]

        # 2. Recording a brand-new attempt 3 days later on /speak/answer starts a new date session!
        new_day_fp = f"koolearn:speaking:q:4179:{local_ymd_from_ms(three_days_later_ms)}"
        assert new_day_fp != expected_fp
        new_day_res = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
                "startMs": three_days_later_ms,
                "steps": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796959200000.mp3",
                        },
                        "responseBody": {"status": 0, "data": 999999},
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )
        assert len(new_day_res["autoCaptures"]) == 1
        assert new_day_res["autoCaptures"][0]["message"]["source_fingerprint"] == new_day_fp

    def test_part2_serial_number_null_fallback_and_array_listen_url(self) -> None:
        base_ms = 1796700400000
        expected_fp = f"koolearn:speaking:q:4180:{local_ymd_from_ms(base_ms)}"
        p2_next_data = {
            "page": "/ielts/speak/[id]",
            "query": {"id": "4180.html", "type": "part2", "tab": "my"},
            "props": {
                "pageProps": {
                    "questionName": "旅游景点",
                    "type": "part2",
                    "questionInfoList": [
                        {
                            "questionInfo": {
                                "id": 4180,
                                "labelId": 1081,
                                "type": "part2",
                                "parentQuestionCode": "ielts--c16_ky_t1_p2",
                                "serialNumber": None,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "questionName": "旅游景点",
                                "questionType": "oral",
                                "question": {
                                    "stem": "<strong>Describe a tourist attraction you enjoyed visiting.</strong> <br> <br>You should say: <br>what this tourist attraction is",
                                    "listenUrl": [
                                        "https://example.invalid/speaking/prompts/p2_cue.mp3"
                                    ],
                                    "model_answer_url": "https://example.invalid/chuguo/ielts/sample_p2.mp3",
                                    "recording_time": {"time": "120", "type": 1},
                                },
                            },
                            "freeQuestion": True,
                        }
                    ],
                }
            },
        }
        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4180.html?type=part2&tab=my",
                "startMs": base_ms,
                "nextData": p2_next_data,
                "steps": [
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/studentList?labelId=1081&parentQuestionCode=ielts--c16_ky_t1_p2&childQuestionCode=ielts--c16_ky_t1_p2&pageSize=20&pageNo=1",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "totalCount": 1,
                                "resultList": [
                                    {
                                        "id": 70022,
                                        "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700400000.mp3",
                                        "recordingTime": 108400,
                                        "createTimeNum": base_ms,
                                        "userType": 0,
                                    }
                                ],
                            },
                        },
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )
        assert len(result["autoCaptures"]) == 1
        msg = result["autoCaptures"][0]["message"]
        assert msg["source_fingerprint"] == expected_fp
        speaking_list = msg["payload"]["dom"]["next_data_speaking_list"]
        assert len(speaking_list) == 1
        assert speaking_list[0]["serialNumber"] == "ielts--c16_ky_t1_p2"
        assert speaking_list[0]["parentQuestionCode"] == "ielts--c16_ky_t1_p2"
        assert speaking_list[0]["question"]["listenUrl"] == [
            "https://example.invalid/speaking/prompts/p2_cue.mp3"
        ]
        # Prompt audio and user recording are reported; official model_answer_url is NOT mixed in
        reported_urls = {
            u["url"]
            for batch in result["mediaDiscovered"]
            for u in batch["message"]["urls"]
        }
        assert "https://example.invalid/speaking/prompts/p2_cue.mp3" in reported_urls
        assert "https://example.invalid/speaking/recordings/ieltsRecord_1796700400000.mp3" in reported_urls
        assert "https://example.invalid/chuguo/ielts/sample_p2.mp3" not in reported_urls

    def test_seasonal_part23_preserves_two_question_datas_and_dual_result_ids(self) -> None:
        base_ms = 1796700700000
        expected_fp = f"koolearn:speaking:part23:1353:{local_ymd_from_ms(base_ms)}"
        fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_seasonal_part23.json").read_text("utf-8"))
        order_body = fixture["pinned_cache"][0]["body"]
        p2_q_body = fixture["pinned_cache"][1]["body"]
        p3_q_body = fixture["pinned_cache"][2]["body"]

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=1353&type=part23",
                "startMs": base_ms,
                "steps": [
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/label/orderQuestionList?parentLabelId=1353",
                        "responseBody": order_body,
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=8001",
                        "responseBody": p2_q_body,
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=8002",
                        "responseBody": p3_q_body,
                    },
                    # Part 2 upload -> test=88101
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": fixture["network_cache"][0]["request_body"],
                        "responseBody": {"status": 0, "data": 88101},
                    },
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&test=88101"},
                    {"type": "advance", "ms": 1000},
                    # Part 3 Q1 upload -> test2=88102
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&questionNo=2&test=88101"},
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": fixture["network_cache"][2]["request_body"],
                        "responseBody": {"status": 0, "data": 88102},
                    },
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&questionNo=2&test=88101&test2=88102"},
                    {"type": "advance", "ms": 1000},
                ],
            }
        )

        assert len(result["autoCaptures"]) == 2
        assert result["autoCaptures"][0]["message"]["source_fingerprint"] == expected_fp
        assert result["autoCaptures"][1]["message"]["source_fingerprint"] == expected_fp

        final_payload = result["autoCaptures"][-1]["message"]["payload"]
        all_urls = [e["url"] for e in final_payload["pinned_cache"] + final_payload["network_cache"]]
        assert any("orderQuestionList?parentLabelId=1353" in u for u in all_urls)
        assert any("getQuestionData?id=8001" in u for u in all_urls)
        assert any("getQuestionData?id=8002" in u for u in all_urls)

        # Prompt audios from BOTH Part 2 and Part 3 were proactively reported
        reported_urls = {
            u["url"]
            for batch in result["mediaDiscovered"]
            for u in batch["message"]["urls"]
        }
        assert "https://example.invalid/speaking/prompts/season_a_p2.mp3" in reported_urls
        assert "https://example.invalid/speaking/prompts/season_a_p3_q1.mp3" in reported_urls
        assert "https://example.invalid/speaking/recordings/ieltsRecord_1796700700000.mp3" in reported_urls
        assert "https://example.invalid/speaking/recordings/ieltsRecord_1796700750000.mp3" in reported_urls

    def test_speaking_media_filter_blocks_stranger_and_teacher_recording_wall_leaks(self) -> None:
        base_ms = 1796700000000
        high_score_html = """
        <html><head><title>剑16 Test 1 Part 1</title></head><body>
          <div class="style_question-header__abc">
            <audio class="prompt-audio" src="https://example.invalid/speaking/prompts/p1_q1.mp3"></audio>
          </div>
          <div class="style_recorded__def">
            <audio class="blob-audio" src="blob:https://liuxue.koolearn.com/local-blob-id"></audio>
            <audio class="user-https-audio" src="https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3"></audio>
          </div>
          <div class="style_record-list__xyz">
            <audio class="teacher-audio" src="https://example.invalid/yd/imfile/teacher/teacher_demo_1.mp3"></audio>
            <audio class="stranger-audio" src="https://example.invalid/recording-wall/stranger_wall_1.mp3"></audio>
          </div>
        </body></html>
        """

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=highScore",
                "startMs": base_ms,
                "html": high_score_html,
                "nextData": _cam16_part1_next_data("highScore"),
                "resourceEntries": [
                    {
                        "name": "https://example.invalid/recording-wall/stranger_resource_timing.mp3",
                        "initiatorType": "audio",
                        "startTime": 100,
                    },
                    {
                        "name": "https://example.invalid/yd/imfile/teacher/teacher_resource_timing.mp3",
                        "initiatorType": "audio",
                        "startTime": 120,
                    },
                ],
                "steps": [
                    {"type": "playAudioSelector", "selector": ".teacher-audio"},
                    {"type": "playAudioSelector", "selector": ".stranger-audio"},
                    {"type": "newAudio", "url": "https://example.invalid/recording-wall/stranger_new_audio.mp3", "play": True},
                    {"type": "advance", "ms": 800},
                    {"type": "capture", "name": "high_score"},
                ],
            }
        )

        reported_urls = {
            u["url"]
            for batch in result["mediaDiscovered"]
            for u in batch["message"]["urls"]
        }
        observed_urls = set(result["captures"]["high_score"]["dom"]["observed_audio_urls"])
        combined = reported_urls | observed_urls

        # Examiner prompt audios & authenticated https style_recorded__ audio are kept
        assert "https://example.invalid/speaking/prompts/p1_q1.mp3" in combined
        assert "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3" in combined

        # ZERO strangers, ZERO teachers, ZERO blob:, ZERO official model_answer_url!
        for leaked in (
            "yd/imfile/teacher/",
            "stranger_wall_1.mp3",
            "stranger_resource_timing.mp3",
            "stranger_new_audio.mp3",
            "blob:",
            "/chuguo/ielts/sample_",
        ):
            assert not any(leaked in u for u in combined), f"Leaked forbidden audio: {leaked} in {combined}"

        # No auto-capture triggered merely by browsing highScore tab
        assert result["autoCaptures"] == []

    def test_get_answer_by_result_id_triggers_speaking_result_with_unified_fingerprint(self) -> None:
        rec_ms = 1796700000000
        expected_fp = f"koolearn:speaking:q:4179:{local_ymd_from_ms(rec_ms)}"
        q_data = _cam16_part1_question_data()

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179&test=998877",
                "startMs": rec_ms + 2 * 86400 * 1000,
                "steps": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4179",
                        "responseBody": q_data,
                    },
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/getAnswerByResultId?resultId=998877",
                        "responseBody": {
                            "status": 0,
                            "data": [
                                {
                                    "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                                    "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                                }
                            ],
                        },
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )

        assert len(result["autoCaptures"]) == 1
        msg = result["autoCaptures"][0]["message"]
        assert msg["source_fingerprint"] == expected_fp
        assert msg["bridge_telemetry"]["trigger_source"] == "network:speaking_result"

    def test_speaking_fixtures_are_sanitized_and_well_formed(self) -> None:
        fixture_names = [
            "koolearn_speaking_cam16_part1_answer.json",
            "koolearn_speaking_cam16_part1_my_records.json",
            "koolearn_speaking_cam16_part2.json",
            "koolearn_speaking_seasonal_part23.json",
        ]
        for name in fixture_names:
            raw = (FIXTURES_DIR / name).read_text("utf-8")
            assert "cookie" not in raw.lower()
            assert "authorization" not in raw.lower()
            data = json.loads(raw)
            assert data["skill_hint"] == "speaking"
            assert data["source_fingerprint"].startswith("koolearn:speaking:")
            assert data["source_url"].startswith("https://liuxue.koolearn.com/ielts/speak/")

    def test_part1_to_part23_transition_isolates_previous_topic_recordings_and_questions(self) -> None:
        day1_ms = 1796700000000
        day2_ms = day1_ms + 2 * 86400 * 1000
        q_data_p1 = _cam16_part1_question_data()
        p23_fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_seasonal_part23.json").read_text("utf-8"))

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
                "startMs": day1_ms,
                "steps": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4179",
                        "responseBody": q_data_p1,
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "labelId": 1081,
                            "parentQuestionCode": "ielts--c16_ky_t1_p1",
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                            "recordingTimeConsuming": 30020,
                            "from": "oral_answer",
                        },
                        "responseBody": {"status": 0, "data": 998877},
                    },
                    {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877"},
                    {"type": "advance", "ms": 1000},
                    # Now jump forward 2 days and navigate to Seasonal Part 2&3 Topic B (id=1353) WITHOUT recording yet
                    {"type": "setClock", "ms": day2_ms},
                    {"type": "pushState", "url": "/ielts/speak/answer?id=1353&type=part23"},
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/label/orderQuestionList?parentLabelId=1353",
                        "responseBody": p23_fixture["pinned_cache"][0]["body"],
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=8001",
                        "responseBody": p23_fixture["pinned_cache"][1]["body"],
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=8002",
                        "responseBody": p23_fixture["pinned_cache"][2]["body"],
                    },
                    {"type": "advance", "ms": 1200},
                    {"type": "capture", "name": "topic_b_browse_only"},
                ],
            }
        )

        # Only Topic A triggered an auto-capture; Topic B browse-only MUST NOT misfire from Topic A's ring entries!
        assert len(result["autoCaptures"]) == 1
        assert result["autoCaptures"][0]["message"]["source_fingerprint"] == (
            f"koolearn:speaking:q:4179:{local_ymd_from_ms(day1_ms)}"
        )

        cap_b = result["captures"]["topic_b_browse_only"]
        # Topic B fingerprint MUST use day2 (NOT Topic A's day1 recording date!) and tier 0 (unrecorded)
        assert cap_b["source_fingerprint"] == f"koolearn:speaking:part23:1353:{local_ymd_from_ms(day2_ms)}"
        assert cap_b["bridge_telemetry"]["completeness_tier"] == 0
        # request_passage_key is serialized on cached entries to preserve topic provenance
        req_keys = {e["url"]: e.get("request_passage_key") for e in cap_b["network_cache"]}
        assert req_keys.get("https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer") == "speak:4179"
        assert req_keys.get("https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=8001") == "speak:1353"

    def test_older_getanswer_never_overwrites_newer_rerecord_signature(self) -> None:
        base_ms = 1796700000000
        q_data = _cam16_part1_question_data()

        result = run_speaking_timeline(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
                "startMs": base_ms,
                "steps": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4179",
                        "responseBody": q_data,
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "parentQuestionCode": "ielts--c16_ky_t1_p1",
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700200000.mp3",
                            "recordingTimeConsuming": 29000,
                            "from": "oral_answer",
                        },
                        "responseBody": {"status": 0, "data": 998877},
                    },
                    {"type": "advance", "ms": 1000},
                    # Stale older getAnswerByResultId response arrives AFTER newer submitOralAnswer
                    {
                        "type": "fetch",
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/recordingWall/getAnswerByResultId?resultId=998877",
                        "responseBody": {
                            "status": 0,
                            "data": [
                                {
                                    "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                                    "recordingUrl": "https://example.invalid/speaking/recordings/ieltsRecord_1796700000000.mp3",
                                }
                            ],
                        },
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )

        # Because the newer submitOralAnswer already won for Q1, stale getAnswerByResultId does NOT change speakingRecordingSig
        assert len(result["autoCaptures"]) == 1


def _extract_purifier_css_and_observer_js() -> tuple[str, str]:
    purifier_src = PURIFIER_SWIFT.read_text(encoding="utf-8")

    css_marker = 'public static let focusCSS: String = #"""\n'
    css_start = purifier_src.index(css_marker) + len(css_marker)
    css_end = purifier_src.index('\n"""#', css_start)
    focus_css = purifier_src[css_start:css_end]

    obs_marker = "public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {"
    obs_fn_start = purifier_src.index(obs_marker)
    obs_start = purifier_src.index('#"""\n', obs_fn_start) + len('#"""\n')
    obs_end = purifier_src.index('\n        """#', obs_start)
    observer_js = purifier_src[obs_start:obs_end].replace("__INITIAL_ENABLED__", "true")

    return focus_css, observer_js


class TestSpeakingPurifierSubQuestionSwitcher:
    def test_focus_css_docks_speaking_subquestion_switcher_bar_and_reserves_bottom_padding(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()

        # 1. Global marketing red footer stays hidden via #footer, while speaking pagination
        #    .style_footer-warp__ without #footer is NEVER globally hidden.
        assert 'html.ielts-wb-pure #footer,\nhtml.ielts-wb-pure #footer[class*="style_footer-warp__"]' in focus_css
        assert not re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_footer-warp__"\]\s*\{[^}]*display\s*:\s*none',
            focus_css,
            re.DOTALL,
        ), "Unqualified [class*='style_footer-warp__'] must never be hidden"

        # 2. Because hiding #footer causes Koolearn's Speak_Main scroll listener to read
        #    offsetTop(#footer) === 0 and drop .style_sticky__, focusCSS must force-dock the
        #    speaking bottom switcher bar (.style_speak__ ~ .style_footer__) to viewport bottom.
        dock_match = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*~\s*\[class\*="style_footer__"\][^{]*\{([^}]*)\}',
            focus_css,
            re.DOTALL,
        )
        assert dock_match is not None, (
            "KoolearnPurifier.focusCSS must dock [class*='style_speak__'] ~ [class*='style_footer__']"
        )
        dock_body = dock_match.group(1)
        assert re.search(r"position\s*:\s*fixed\s*!important", dock_body)
        assert re.search(r"bottom\s*:\s*0\s*!important", dock_body)
        assert re.search(r"left\s*:\s*0\s*!important", dock_body)
        assert re.search(r"right\s*:\s*0\s*!important", dock_body)
        assert re.search(r"display\s*:\s*block\s*!important", dock_body)
        assert re.search(r"visibility\s*:\s*visible\s*!important", dock_body)
        assert re.search(r"pointer-events\s*:\s*auto\s*!important", dock_body)

        # 3. Speaking container reserves bottom padding >= 64px bar height so last recording is never covered
        speak_match = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*\{([^}]*)\}',
            focus_css,
            re.DOTALL,
        )
        assert speak_match is not None
        pad_match = re.search(r"padding-bottom\s*:\s*(\d+)px\s*!important", speak_match.group(1))
        assert pad_match is not None and int(pad_match.group(1)) >= 80, (
            "style_speak__ must reserve >= 80px bottom padding to clear the 64px fixed switcher bar"
        )

        # 4. Numbered switcher buttons (1..6) and active state use Apple-minimal tokens (no hardcoded #007AFF)
        active_btn_match = re.search(
            r'\[class\*="style_footer-warp__"\]\s+ul\s+li\[class\*="style_active__"\][^{]*\{([^}]*)\}',
            focus_css,
            re.DOTALL,
        )
        assert active_btn_match is not None
        assert "var(--accent)" in active_btn_match.group(1)
        assert "#007aff" not in focus_css.lower()

        # 5. Existing ad/VIP/sidebar purification stays intact
        for selector in (
            '[class*="style_speak-sider__"]',
            '[class*="style_sider-app-qrcode__"]',
            '[class*="style_isTeacher-vip__"]',
            '[class*="style_advert__"]',
        ):
            assert selector in focus_css

    def test_observer_script_protects_speaking_subquestion_switcher_while_tagging_clutter(self) -> None:
        _, observer_js = _extract_purifier_css_and_observer_js()

        probe = r"""
const vm = require("vm");
const observerSource = process.argv[1];

function makeEl(tagName, { id = "", className = "", text = "", attrs = {} } = {}) {
  const el = {
    nodeType: 1,
    tagName: tagName.toUpperCase(),
    id,
    className,
    _text: text,
    children: [],
    parentElement: null,
    isConnected: true,
    attributes: { ...attrs },
    get childElementCount() {
      return this.children.length;
    },
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join("");
    },
    getAttribute(k) {
      if (k === "class") return this.className;
      if (k === "id") return this.id;
      return k in this.attributes ? this.attributes[k] : null;
    },
    setAttribute(k, v) {
      this.attributes[k] = String(v);
    },
    removeAttribute(k) {
      delete this.attributes[k];
    },
    hasAttribute(k) {
      return k in this.attributes;
    },
    appendChild(child) {
      child.parentElement = this;
      this.children.push(child);
      return child;
    },
    matches(sel) {
      return matchesSelectorList(this, sel);
    },
    closest(sel) {
      let cur = this;
      while (cur) {
        if (matchesSelectorList(cur, sel)) return cur;
        cur = cur.parentElement;
      }
      return null;
    },
    querySelectorAll(sel) {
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
      return this.querySelectorAll(sel)[0] || null;
    },
  };
  return el;
}

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tagMatch = rest.match(/^([a-zA-Z0-9]+)/);
  if (tagMatch) {
    if (el.tagName !== tagMatch[1].toUpperCase()) return false;
    rest = rest.slice(tagMatch[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
      rest = rest.slice(m[0].length);
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
      rest = rest.slice(m[0].length);
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      const val = String(el.getAttribute(m[1]) || "");
      if (!val.includes(m[2])) return false;
      rest = rest.slice(m[0].length);
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      const val = String(el.getAttribute(m[1]) || "");
      if (!val.startsWith(m[2])) return false;
      rest = rest.slice(m[0].length);
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      const val = String(el.getAttribute(m[1]) || "");
      if (val !== m[2]) return false;
      rest = rest.slice(m[0].length);
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
      rest = rest.slice(m[0].length);
    } else {
      return false;
    }
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  let i = 0;
  const s = sel.trim();
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && (s[i] === ">" || s[i] === "~" || s[i] === "+")) {
        tokens.push(s[i]);
        i += 1;
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (s[i] === ">" || s[i] === "~" || s[i] === "+") {
      tokens.push(s[i]);
      i += 1;
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    let start = i;
    let bracket = 0;
    let paren = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") bracket += 1;
      else if (ch === "]") bracket = Math.max(0, bracket - 1);
      else if (ch === "(") paren += 1;
      else if (ch === ")") paren = Math.max(0, paren - 1);
      else if (bracket === 0 && paren === 0 && (/\s/.test(ch) || ch === ">" || ch === "~" || ch === "+")) {
        break;
      }
      i += 1;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (tokens.length === 0) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") {
      return matchAt(node.parentElement, idx - 2);
    }
    if (comb === " ") {
      let cur = node.parentElement;
      while (cur) {
        if (matchAt(cur, idx - 2)) return true;
        cur = cur.parentElement;
      }
      return false;
    }
    if (comb === "~") {
      const parent = node.parentElement;
      if (!parent) return false;
      const myIdx = parent.children.indexOf(node);
      for (let k = myIdx - 1; k >= 0; k -= 1) {
        if (matchAt(parent.children[k], idx - 2)) return true;
      }
      return false;
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, selectorList) {
  return String(selectorList)
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
    .some((s) => matchComplex(el, s));
}

// Build realistic Koolearn /ielts/speak/4181.html DOM (C16-T1-P3 旅游景点, 6 sub-questions)
const body = makeEl("body");
const nextRoot = body.appendChild(makeEl("div", { id: "__next" }));
const header = nextRoot.appendChild(makeEl("div", { className: "style_header-wrap__Wdsd5 practice-home-header" }));
const navWrap = header.appendChild(makeEl("div", { className: "style_nav-menu-wrap__IrPGm" }));
const navUl = navWrap.appendChild(makeEl("ul"));
const courseNavLi = navUl.appendChild(makeEl("li"));
courseNavLi.appendChild(makeEl("a", { className: "style_nav-label__pUm6N", text: "课程" }));

const contentWrap = nextRoot.appendChild(makeEl("div", { className: "style_content-wrap__wEcq9" }));
const speakRoot = contentWrap.appendChild(makeEl("div", { className: "style_speak__M4_rb" }));
const speakWrap = speakRoot.appendChild(makeEl("div", { className: "style_speak-wrap__Ss8oo" }));
const speakMain = speakWrap.appendChild(makeEl("div", { className: "style_speak-main__K_P52" }));
speakMain.appendChild(makeEl("div", { className: "style_speak-main-top__XS4VS", text: "C16-T1-P3 旅游景点" }));
const speakSider = speakWrap.appendChild(makeEl("div", { className: "style_speak-sider___PPFv" }));
const vipUpsellBtn = speakSider.appendChild(makeEl("a", { className: "style_vip-btn__abc", text: "开通VIP" }));

// Bottom sub-question switcher bar (without style_sticky__, reproducing #footer hidden state)
const speakFooter = contentWrap.appendChild(makeEl("div", { className: "style_footer__uSAkM" }));
const speakFooterWrap = speakFooter.appendChild(makeEl("div", { className: "style_footer-warp__EbCPD" }));
const pagerUl = speakFooterWrap.appendChild(makeEl("ul"));
const pagerButtons = [];
for (let n = 1; n <= 6; n += 1) {
  const li = pagerUl.appendChild(
    makeEl("li", { className: n === 1 ? "style_active__Ovuuj" : "", text: String(n) })
  );
  pagerButtons.push(li);
}
// Even if a button/link inside the speaking footer matches generic upsell text, critical protection preserves it
const protectedFooterProbeBtn = speakFooterWrap.appendChild(
  makeEl("button", { text: "立即领取" })
);

// Global marketing red footer (#footer)
const globalFooter = nextRoot.appendChild(
  makeEl("div", { id: "footer", className: "style_footer-warp__F2XBv" })
);
const globalFooterUpsell = globalFooter.appendChild(makeEl("a", { text: "新东方雅思Pro" }));

const docEl = {
  classList: {
    _set: new Set(["ielts-wb-pure"]),
    toggle(c, force) {
      if (force) this._set.add(c);
      else this._set.delete(c);
    },
    contains(c) {
      return this._set.has(c);
    },
  },
};

const sandbox = {
  URL,
  console,
  setTimeout: (fn) => { fn(); return 1; },
  clearTimeout: () => {},
  location: {
    href: "https://liuxue.koolearn.com/ielts/speak/4181.html",
    hostname: "liuxue.koolearn.com",
    pathname: "/ielts/speak/4181.html",
  },
  document: {
    readyState: "complete",
    visibilityState: "visible",
    documentElement: docEl,
    body,
    querySelectorAll: (sel) => body.querySelectorAll(sel),
    querySelector: (sel) => body.querySelector(sel),
    addEventListener: () => {},
  },
  __ieltsWorkbenchDomObserver: {
    subscribeBodySubtree: () => {},
    unsubscribeBodySubtree: () => {},
  },
  addEventListener: () => {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;

vm.createContext(sandbox);
vm.runInContext(observerSource, sandbox);

const pureOnState = {
  pureClassOn: docEl.classList.contains("ielts-wb-pure"),
  speakFooterClutter: speakFooter.getAttribute("data-ielts-wb-clutter"),
  speakFooterWrapClutter: speakFooterWrap.getAttribute("data-ielts-wb-clutter"),
  pagerUlClutter: pagerUl.getAttribute("data-ielts-wb-clutter"),
  pagerBtnClutters: pagerButtons.map((b) => b.getAttribute("data-ielts-wb-clutter")),
  protectedFooterProbeClutter: protectedFooterProbeBtn.getAttribute("data-ielts-wb-clutter"),
  courseNavClutter: courseNavLi.getAttribute("data-ielts-wb-clutter"),
  vipUpsellClutter: vipUpsellBtn.getAttribute("data-ielts-wb-clutter"),
  globalFooterUpsellClutter: globalFooterUpsell.getAttribute("data-ielts-wb-clutter"),
};

sandbox.__ieltsWorkbenchSetPureMode(false);
const pureOffClass = docEl.classList.contains("ielts-wb-pure");

process.stdout.write(JSON.stringify({ pureOnState, pureOffClass }));
"""
        proc = subprocess.run(
            ["node", "-e", probe, observer_js],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
            check=True,
        )
        out = json.loads(proc.stdout)
        state = out["pureOnState"]

        assert state["pureClassOn"] is True
        assert state["speakFooterClutter"] is None
        assert state["speakFooterWrapClutter"] is None
        assert state["pagerUlClutter"] is None
        assert state["pagerBtnClutters"] == [None, None, None, None, None, None]
        assert state["protectedFooterProbeClutter"] is None, (
            "Speaking bottom sub-question switcher bar must be covered by CRITICAL_PROTECTED_SELECTOR"
        )
        # Marketing nav, sidebar VIP upsell, and global #footer upsell are STILL tagged as clutter
        assert state["courseNavClutter"] == "1"
        assert state["vipUpsellClutter"] == "1"
        assert state["globalFooterUpsellClutter"] == "1"
        # Pure mode toggle remains cleanly reversible
        assert out["pureOffClass"] is False


class TestKoolearnPurifierAlignmentAndPalette:
    @staticmethod
    def _strip_css_comments(css: str) -> str:
        return re.sub(r"/\*.*?\*/", "", css, flags=re.DOTALL)

    def test_focus_css_defines_apple_minimal_tokens_and_zero_off_palette_brand_hexes(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()
        uncommented = self._strip_css_comments(focus_css)

        # Balanced braces sanity check
        assert uncommented.count("{") == uncommented.count("}") and uncommented.count("{") > 50

        token_block = re.search(r"html\.ielts-wb-pure\s*\{([^}]*)\}", uncommented, re.DOTALL)
        assert token_block is not None, "html.ielts-wb-pure must declare Apple-minimal CSS variables"
        tokens = token_block.group(1)
        for expected in (
            "color-scheme: light;",
            "--ink: #181818;",
            "--ink-2: #6A6A6A;",
            "--canvas: #FFFFFF;",
            "--surface: #F5F5F7;",
            "--hairline: #E8E8ED;",
            "--accent: #0071E3;",
            "--page-w-narrow: min(960px, calc(100% - 48px));",
            "--page-w-wide: min(1160px, calc(100% - 48px));",
        ):
            assert expected in tokens, f"Missing expected purifier token declaration: {expected}"

        forbidden_hexes = (
            "#007aff",
            "#6766dd",
            "#5c5cc7",
            "#897ae3",
            "#e31837",
            "#347efa",
            "#10b3b8",
            "#ff7415",
            "#9c5314",
            "#3c00bb",
            "#4c91ff",
            "#4c88ff",
        )
        lowered = uncommented.lower()
        for bad_hex in forbidden_hexes:
            assert bad_hex not in lowered, f"Off-palette brand color {bad_hex} leaked into focusCSS"

    def test_speaking_detail_flush_alignment_and_residual_purple_scrub(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()
        uncommented = self._strip_css_comments(focus_css)

        # 1. Speaking outer rail & zero-inset flush alignment across Title, Prompt card, Tabs, Rows & Footer
        assert re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*\{[^}]*width:\s*var\(--page-w-narrow\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_title__"\]\s*\{[^}]*padding:\s*16px 0\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem__"\]\s*\{[^}]*padding:\s*24px 0\s*!important',
            uncommented,
            re.DOTALL,
        )
        stem_card = re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem-content__"\]\s*\{([^}]*)\}',
            uncommented,
            re.DOTALL,
        )
        assert stem_card is not None
        assert "width: 100% !important" in stem_card.group(1)
        assert "background: var(--surface) !important" in stem_card.group(1)
        assert "border-radius: 12px !important" in stem_card.group(1)

        assert re.search(
            r'\[class\*="style_answer-frame__"\]\s+\[class\*="style_answer-frame-nav__"\]\s+a\s*\{[^}]*margin:\s*0\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_record-list__"\]\s+\[class\*="style_item__"\]\s*\{[^}]*margin:\s*0\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_footer__"\]\s+\[class\*="style_footer-warp__"\]\s+ul\s*\{[^}]*width:\s*var\(--page-w-narrow\)\s*!important',
            uncommented,
            re.DOTALL,
        )

        # 2. Examiner audio button, scrubber track/thumb, collapse/expand chevrons & recording players
        assert re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_contral__"\]\s*\{[^}]*background:\s*var\(--accent\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_progress__"\]\s+\[class\*="style_pass__"\]\s+a\s*\{[^}]*background:\s*var\(--accent\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        operate_block = re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem-audio__"\]\s+\[class\*="style_operate__"\],\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_Operate__"\]\s*\{([^}]*)\}',
            uncommented,
            re.DOTALL,
        )
        assert operate_block is not None
        assert "background-image: none !important" in operate_block.group(1)
        assert "color: var(--ink-2) !important" in operate_block.group(1)
        assert re.search(
            r'\[class\*="style_operate__"\]\[class\*="style_isDown__"\]::after,\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_Operate__"\]::after\s*\{[^}]*transform:\s*rotate\(180deg\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_Operate__"\]\[class\*="style_isDown__"\]::after\s*\{[^}]*transform:\s*rotate\(0deg\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_record-list__"\]\s+\[class\*="style_audio__"\]\s+\[class\*="style_play__"\]:hover::after,\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_record-list__"\]\s+\[class\*="style_audio__"\]\s+\[class\*="style_pause__"\]::after\s*\{[^}]*filter:\s*brightness\(0\)\s+saturate\(100%\)',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_audio__"\]\[class\*="style_isPause__"\]\s+\[class\*="style_progress__"\]\s+a[^}]*background:\s*var\(--accent\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_star__"\]\s*\{[^}]*background:\s*var\(--surface\)\s*!important',
            uncommented,
            re.DOTALL,
        )
        assert re.search(
            r'\[class\*="style_question-header-bar__"\]\s+\[class\*="style_back-view__"\]:hover\s+\[class\*="style_back-icon__"\]',
            uncommented,
        )

    def test_cross_subpage_container_unification_and_collision_guards(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()
        uncommented = self._strip_css_comments(focus_css)

        # Narrow & wide width tokens applied across Practice List, Mock List, Writing, Listen/Read, Lyric & Mock Result
        for narrow_sel in (
            'html.ielts-wb-pure [class*="style_home-wrapper__"]',
            'html.ielts-wb-pure [class*="List_wrapper__"]',
            'html.ielts-wb-pure [class*="style_speak__"]',
            'html.ielts-wb-pure [class*="style_footer__"] [class*="style_footer-warp__"] ul',
        ):
            assert narrow_sel in uncommented

        for wide_sel in (
            'html.ielts-wb-pure [class*="style_write__"]',
            'html.ielts-wb-pure [class*="style_content-area__"]',
            'html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-list__"]',
            'html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-con__"]',
            'html.ielts-wb-pure [class*="style_audio-warp-w__"]',
            'html.ielts-wb-pure [class*="Result_wrap__"]',
        ):
            assert wide_sel in uncommented

        # Practice List header wrapper clears legacy 20px side margin so columns align strictly with rows
        assert re.search(
            r'\[class\*="style_search-table-head__"\]\s+\[class\*="style_head-wrap__"\]\s*\{[^}]*margin:\s*0\s*!important',
            uncommented,
            re.DOTALL,
        )

        # Writing Result empty-left collapse expands full width flush with title bar
        assert re.search(
            r'\[data-ielts-wb-empty-left="1"\]\s*\+\s*\[class\*="style_result-stem__"\]\s*\{[^}]*max-width:\s*none\s*!important',
            uncommented,
            re.DOTALL,
        )

        # Cross-module collision guard #1: Listen/Read Answer outer surface tint never stains Speaking/Writing tab bar
        assert 'html.ielts-wb-pure #__next > [class*="style_answer-warp__"]' in uncommented
        assert re.search(
            r'\[class\*="style_answer-frame__"\]\s+\[class\*="style_answer-warp__"\]\s*\{[^}]*background:\s*var\(--canvas\)\s*!important',
            uncommented,
            re.DOTALL,
        )

        # Cross-module collision guard #2: Listening Lyric dark audio bar wrapper stays transparent
        assert re.search(
            r'\[class\*="style_main-wrap__"\]\s+\[class\*="style_audio-warp__"\]\s+\[class\*="style_progress__"\]\s*\{[^}]*background:\s*transparent\s*!important',
            uncommented,
            re.DOTALL,
        )

    def test_purifier_css_never_hides_bridge_critical_dom_nodes(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()
        uncommented = self._strip_css_comments(focus_css)

        protected_tokens = (
            "style_stem-question__",
            "style_stem-content__",
            "style_stem-audio__",
            "style_record-list__",
            "style_text-warp__",
            "style_my-answer-list__",
            "style_answer-con__",
            "style_result-stem__",
            "style_title-num-place__",
            "style_title-num__",
            "style_speak-main__",
            "style_write-main__",
            "dxlogin",
            "geetest",
        )

        for selector_block, body in re.findall(r"([^{}]+)\{([^{}]*)\}", uncommented):
            if not re.search(r"\b(?:display\s*:\s*none|visibility\s*:\s*hidden)\b", body):
                continue
            for sel in selector_block.split(","):
                sel_clean = sel.strip()
                # Pseudo-elements (e.g. ::before / ::after decorative dividers) are safe to hide
                if "::before" in sel_clean or "::after" in sel_clean:
                    continue
                # Exclude `:not(...)` safety exclusions (e.g. `:not(.dxlogin-root):not([class*="geetest"])`)
                sel_without_not = re.sub(r":not\([^)]*\)", "", sel_clean)
                for token in protected_tokens:
                    assert token not in sel_without_not, (
                        f"Bridge-critical selector `{token}` must never be hidden by focusCSS: `{sel_clean}`"
                    )




