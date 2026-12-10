from __future__ import annotations

import base64
import json
import os
import re
import shutil
import sqlite3
import subprocess
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = Path(os.environ.get("IELTS_CLI_BIN") or (REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"))
BRIDGE_JS = REPO_ROOT / "app" / "Sources" / "Web" / "KoolearnCaptureBridge.js"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

BROWSER_HARNESS_RUNNER = r"""
const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const pageUrl = config.pageUrl;
const html = config.html || "";
const scriptedRequests = config.requests || [];
const bridgePath = config.bridgePath;

function stripTags(str) {
  return str.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim();
}

function extractTitle(markup) {
  const m = markup.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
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

function extractElements(markup) {
  const nodes = [];
  const tagRegex = /<(h1|h2|h3|div|section|span|p|header|main|textarea|audio)\b([^>]*)>([\s\S]*?)<\/\1>/gi;
  let match;
  while ((match = tagRegex.exec(markup)) !== null) {
    const tagName = match[1].toUpperCase();
    const attrsRaw = match[2] || "";
    const innerHtml = match[3] || "";
    const { attrs, dataset } = parseAttrs(attrsRaw);
    const text = stripTags(innerHtml);
    const parentNode = {
      tagName,
      className: attrs["class"] || "",
      id: attrs["id"] || "",
      src: attrs["src"] || "",
      type: attrs["type"] || "",
      parentElement: null,
      innerHTML: innerHtml,
      innerText: text,
      textContent: text,
      value: tagName === "TEXTAREA" ? text : "",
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
    nodes.push(parentNode);

    if (tagName === "AUDIO") {
      const sourceRegex = /<source\b([^>]*)\/?>/gi;
      let sm;
      while ((sm = sourceRegex.exec(innerHtml)) !== null) {
        const parsed = parseAttrs(sm[1] || "");
        nodes.push({
          tagName: "SOURCE",
          className: parsed.attrs["class"] || "",
          id: parsed.attrs["id"] || "",
          src: parsed.attrs["src"] || "",
          type: parsed.attrs["type"] || "",
          parentElement: parentNode,
          innerHTML: "",
          innerText: "",
          textContent: "",
          value: "",
          dataset: parsed.dataset,
          getAttribute(name) {
            const key = String(name).toLowerCase();
            return key in parsed.attrs ? parsed.attrs[key] : null;
          },
          querySelector() {
            return null;
          },
          querySelectorAll() {
            return [];
          },
        });
      }
    }
  }
  return nodes;
}

function matchSimpleToken(node, sel) {
  const s = sel.trim();
  if (!s || !node) return false;
  const attrPresence = s.match(/^([a-z0-9]*)?\[([a-zA-Z0-9_-]+)\]$/i);
  if (attrPresence) {
    const tagPart = attrPresence[1];
    const attrName = attrPresence[2].toLowerCase();
    if (tagPart && node.tagName !== tagPart.toUpperCase()) return false;
    return typeof node.getAttribute === "function" && node.getAttribute(attrName) !== null;
  }
  const attrContains = s.match(/^([a-z0-9]*)?\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]$/i);
  if (attrContains) {
    const tagPart = attrContains[1];
    const attrName = attrContains[2].toLowerCase();
    const needle = attrContains[3];
    if (tagPart && node.tagName !== tagPart.toUpperCase()) return false;
    const val = attrName === "class" ? node.className || "" : String(node.getAttribute(attrName) || "");
    return val.includes(needle);
  }
  if (s.startsWith(".")) {
    const cls = s.slice(1);
    return node.className.split(/\s+/).includes(cls);
  }
  if (s.startsWith("#")) {
    return node.id === s.slice(1);
  }
  if (s.includes(".")) {
    const [tag, cls] = s.split(".");
    return node.tagName === tag.toUpperCase() && node.className.split(/\s+/).includes(cls);
  }
  return node.tagName === s.toUpperCase();
}

function matchSingleSelector(node, sel) {
  const tokens = String(sel || "").trim().split(/\s+/).filter(Boolean);
  if (tokens.length === 0) return false;
  if (!matchSimpleToken(node, tokens[tokens.length - 1])) return false;
  let cur = node.parentElement || null;
  for (let i = tokens.length - 2; i >= 0; i -= 1) {
    let matched = false;
    while (cur) {
      if (matchSimpleToken(cur, tokens[i])) {
        matched = true;
        cur = cur.parentElement || null;
        break;
      }
      cur = cur.parentElement || null;
    }
    if (!matched) return false;
  }
  return true;
}

function matchSelector(nodes, selectorList) {
  const parts = String(selectorList).split(",").map((p) => p.trim()).filter(Boolean);
  return nodes.filter((node) => parts.some((part) => matchSingleSelector(node, part)));
}

const bodyMatch = html.match(/<body[^>]*>([\s\S]*?)<\/body>/i);
const bodyHtml = bodyMatch ? bodyMatch[1] : html;
const bodyText = stripTags(bodyHtml);
const allNodes = extractElements(bodyHtml);

const parsedLocation = new URL(pageUrl);
const locationObj = {
  href: parsedLocation.href,
  origin: parsedLocation.origin,
  protocol: parsedLocation.protocol,
  host: parsedLocation.host,
  hostname: parsedLocation.hostname,
  pathname: parsedLocation.pathname,
  search: parsedLocation.search,
  hash: parsedLocation.hash,
  toString() {
    return this.href;
  },
};

const classSet = new Set();
const documentElement = {
  tagName: "HTML",
  innerText: bodyText,
  textContent: bodyText,
  outerHTML: html,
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
  tagName: "BODY",
  innerHTML: bodyHtml,
  innerText: bodyText,
  textContent: bodyText,
  querySelector: (sel) => matchSelector(allNodes, sel)[0] || null,
  querySelectorAll: (sel) => matchSelector(allNodes, sel),
};

const documentObj = {
  title: config.pageTitle !== undefined ? config.pageTitle : extractTitle(html),
  URL: parsedLocation.href,
  readyState: "complete",
  documentElement,
  body: bodyElement,
  querySelector: (sel) => matchSelector(allNodes, sel)[0] || null,
  querySelectorAll: (sel) => matchSelector(allNodes, sel),
  getElementById: (id) => allNodes.find((n) => n.id === id) || null,
  addEventListener() {},
  removeEventListener() {},
};

if (config.nextData !== undefined) {
  globalThis.__NEXT_DATA__ = config.nextData;
}

const responseByUrl = new Map();
for (const req of scriptedRequests) {
  const abs = new URL(req.url, pageUrl).href;
  responseByUrl.set(abs, req);
}

const transportStats = { fetchCalls: 0, xhrCalls: 0 };

function hostFetch(input, init) {
  transportStats.fetchCalls += 1;
  const rawUrl = typeof input === "string" ? input : input && input.url ? input.url : String(input);
  const absUrl = new URL(rawUrl, pageUrl).href;
  const spec = responseByUrl.get(absUrl);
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
    typeof spec.body === "string" ? spec.body : JSON.stringify(spec.body);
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
    this.onreadystatechange = null;
    this.onload = null;
    this.onloadend = null;
  }
  open(method, url) {
    this._method = method || "GET";
    this.responseURL = new URL(url, pageUrl).href;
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
  send() {
    transportStats.xhrCalls += 1;
    const spec = responseByUrl.get(this.responseURL);
    const contentType = (spec && spec.contentType) || "application/json";
    const rawBody = spec
      ? typeof spec.body === "string"
        ? spec.body
        : JSON.stringify(spec.body)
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

globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.location = locationObj;
globalThis.document = documentObj;
globalThis.fetch = hostFetch;
globalThis.XMLHttpRequest = HostXMLHttpRequest;
globalThis.addEventListener = () => {};
globalThis.removeEventListener = () => {};
if (Array.isArray(config.performanceResources)) {
  const perfNow = typeof config.perfNow === "number" ? config.perfNow : 1000;
  globalThis.performance = {
    now: () => perfNow,
    getEntriesByType(type) {
      return type === "resource" ? config.performanceResources : [];
    },
  };
}

const bridgeSource = fs.readFileSync(bridgePath, "utf8");
vm.runInThisContext(bridgeSource, { filename: bridgePath });

const statsAfterLoad = { ...transportStats };

async function runScenario() {
  const callerObservations = [];
  for (const req of scriptedRequests) {
    if (req.transport === "xhr") {
      const xhr = new window.XMLHttpRequest();
      xhr.open(req.method || "GET", req.url, true);
      xhr.send();
      callerObservations.push({
        url: req.url,
        status: xhr.status,
        textLength: (xhr.responseText || "").length,
      });
    } else {
      const resp = await window.fetch(req.url, { method: req.method || "GET" });
      const text = await resp.text();
      callerObservations.push({
        url: req.url,
        status: resp.status,
        textLength: text.length,
      });
    }
  }

  // Allow any async Response.clone() promises inside the bridge to settle
  await new Promise((resolve) => setTimeout(resolve, 25));

  const statsBeforeCapture = { ...transportStats };
  const bridge = window.__ieltsWorkbenchBridge;
  if (!bridge || typeof bridge.capture !== "function") {
    throw new Error("window.__ieltsWorkbenchBridge.capture() was not registered");
  }
  const captured = bridge.capture();
  const statsAfterCapture = { ...transportStats };

  process.stdout.write(
    JSON.stringify({
      statsAfterLoad,
      statsBeforeCapture,
      statsAfterCapture,
      callerObservations,
      captured,
    })
  );
}

runScenario().catch((err) => {
  process.stderr.write(String(err && err.stack ? err.stack : err));
  process.exit(1);
});
"""


def _run_bridge_scenario(
    *,
    page_url: str,
    html: str,
    requests: list[dict[str, Any]],
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    performance_resources: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    assert BRIDGE_JS.exists(), f"Capture bridge script missing: {BRIDGE_JS}"
    runtime = shutil.which("node")
    assert runtime is not None, "JavaScript runtime executable not found on PATH"

    config: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "requests": requests,
        "bridgePath": str(BRIDGE_JS),
    }
    if page_title is not None:
        config["pageTitle"] = page_title
    if next_data is not None:
        config["nextData"] = next_data
    if performance_resources is not None:
        config["performanceResources"] = performance_resources

    result = subprocess.run(
        [runtime, "-e", BROWSER_HARNESS_RUNNER],
        input=json.dumps(config),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, (
        f"Bridge execution failed with exit code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _invoke_cli(
    subcommand: str,
    payload: dict[str, Any],
    *,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"Core CLI executable not built yet: {CLI_BIN}"
    proc_env = os.environ.copy()
    if env:
        proc_env.update(env)
    result = subprocess.run(
        [str(CLI_BIN), subcommand],
        input=json.dumps(payload),
        cwd=str(REPO_ROOT),
        env=proc_env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, (
        f"ielts-cli {subcommand} failed with exit code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _invoke_parse_capture(payload: dict[str, Any]) -> dict[str, Any]:
    return _invoke_cli("parse-capture", payload)


class TestCaptureBridgeNetworkBuffer:
    def test_bridge_loads_and_captures_without_initiating_extra_requests(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1",
            html=html,
            requests=[],
        )

        assert outcome["statsAfterLoad"] == {"fetchCalls": 0, "xhrCalls": 0}
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 0}

        captured = outcome["captured"]
        assert captured["source_url"] == (
            "https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1"
        )
        assert "剑桥雅思18" in captured["page_title"]
        assert captured["skill_hint"] == "listening"
        assert isinstance(captured["dom"], dict)
        assert "Cambridge 18 Test 1" in json.dumps(captured["dom"], ensure_ascii=False)
        assert captured["network_cache"] == []

    def test_bridge_caches_same_origin_relevant_fetch_and_xhr_responses_passively(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        requests = [
            {
                "transport": "fetch",
                "url": "/api/exam/report/detail?id=101",
                "body": {"code": 0, "data": {"paperName": "Cambridge 18 Test 1", "correctCount": 25}},
            },
            {
                "transport": "xhr",
                "url": "https://ielts.koolearn.com/api/paper/analysis?id=101",
                "body": {"code": 0, "data": {"questionList": [{"q_num": 1, "answer": "45"}]}},
            },
        ]
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1",
            html=html,
            requests=requests,
        )

        # Bridge must never initiate extra network requests beyond the page's own calls
        assert outcome["statsAfterLoad"] == {"fetchCalls": 0, "xhrCalls": 0}
        assert outcome["statsBeforeCapture"] == {"fetchCalls": 1, "xhrCalls": 1}
        assert outcome["statsAfterCapture"] == {"fetchCalls": 1, "xhrCalls": 1}

        # Caller must still receive intact responses
        assert all(obs["status"] == 200 and obs["textLength"] > 10 for obs in outcome["callerObservations"])

        cache = outcome["captured"]["network_cache"]
        assert len(cache) == 2
        cached_urls = [entry["url"] for entry in cache]
        assert any("/api/exam/report/detail" in u for u in cached_urls)
        assert any("/api/paper/analysis" in u for u in cached_urls)

    def test_bridge_enforces_fifteen_entry_ring_buffer_limit(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        requests = [
            {
                "transport": "fetch" if i % 2 == 0 else "xhr",
                "url": f"/api/question/item/{i}",
                "body": {"code": 0, "seq": i, "question": f"Prompt {i}"},
            }
            for i in range(1, 21)
        ]
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1",
            html=html,
            requests=requests,
        )

        cache = outcome["captured"]["network_cache"]
        assert len(cache) == 15
        cached_seqs = [entry["body"]["seq"] for entry in cache]
        assert cached_seqs == list(range(6, 21))

    def test_bridge_ignores_irrelevant_non_json_and_cross_origin_responses(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        requests = [
            {
                "transport": "fetch",
                "url": "/api/marketing/banner",
                "body": {"promo": "Buy IELTS VIP Course"},
            },
            {
                "transport": "xhr",
                "url": "/api/telemetry/heartbeat",
                "body": {"ok": True, "ts": 12345},
            },
            {
                "transport": "fetch",
                "url": "/api/exam/report/html-view",
                "contentType": "text/html",
                "body": "<html><body>Not JSON</body></html>",
            },
            {
                "transport": "fetch",
                "url": "https://tracker.thirdparty.example/api/exam/report",
                "body": {"question": "cross-origin must not be cached"},
            },
            {
                "transport": "fetch",
                "url": "/api/practice/report/summary",
                "body": {"code": 0, "report": {"score": 25}},
            },
        ]
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1",
            html=html,
            requests=requests,
        )

        cache = outcome["captured"]["network_cache"]
        assert len(cache) == 1
        assert "/api/practice/report/summary" in cache[0]["url"]

    def test_bridge_handles_minimal_unknown_page_without_throwing(self) -> None:
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/unrecognized/empty-shell",
            html="<html><head></head><body></body></html>",
            requests=[],
            page_title="",
        )
        captured = outcome["captured"]
        assert set(["source_url", "page_title", "skill_hint", "dom", "network_cache"]).issubset(
            captured.keys()
        )
        assert captured["source_url"] == "https://ielts.koolearn.com/unrecognized/empty-shell"
        assert captured["network_cache"] == []


class TestCapturePayloadParser:
    def test_listening_capture_parses_structured_forty_questions_and_band(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_listening_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 25
        assert parsed["band_score"] == 6.0
        assert parsed["part_breakdown"] == {"p1": 8, "p2": 6, "p3": 5, "p4": 6}

        items = parsed["items"]
        assert len(items) == 40
        by_num = {item["q_num"]: item for item in items}
        assert set(by_num.keys()) == set(range(1, 41))

        required_item_keys = {
            "q_num",
            "part",
            "question_type",
            "question_text",
            "user_answer",
            "correct_answer",
            "is_correct",
            "transcript_excerpt",
        }
        for item in items:
            assert required_item_keys.issubset(item.keys())

        assert by_num[1]["is_correct"] is True
        assert by_num[4]["user_answer"] == ""
        assert by_num[4]["correct_answer"] == "suitcases"
        assert by_num[4]["is_correct"] is False
        assert by_num[16]["user_answer"] == "Monday"
        assert by_num[16]["correct_answer"] == "Friday"

    def test_reading_capture_parses_structured_academic_reading_and_band(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_reading_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 32
        assert parsed["band_score"] == 7.0
        assert parsed["part_breakdown"] == {"p1": 12, "p2": 10, "p3": 10}

        items = parsed["items"]
        assert len(items) == 40
        assert {item["part"] for item in items} == {1, 2, 3}
        by_num = {item["q_num"]: item for item in items}
        assert by_num[9]["question_type"] == "tfng"
        assert by_num[9]["user_answer"] == "FALSE"
        assert by_num[9]["correct_answer"] == "NOT GIVEN"
        assert by_num[9]["is_correct"] is False

    def test_writing_task2_capture_parses_structured_essay_payload(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_writing_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task2"
        assert parsed["test_name"] == "Cambridge 18 Test 2 Writing Task 2"
        assert "public transport" in parsed["prompt_text"]
        assert "Traffic congestion" in parsed["essay_text"]
        assert parsed["word_count"] == 250
        assert parsed["duration_sec"] == 2280
        assert parsed["image_url"] == ""

    def test_writing_task1_capture_parses_structured_essay_with_chart_image(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_writing_task1_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)

        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task1"
        assert parsed["test_name"] == "Cambridge 18 Test 1 Writing Task 1"
        assert "households with internet access" in parsed["prompt_text"]
        assert "The line graph compares" in parsed["essay_text"]
        assert parsed["word_count"] == 152
        assert parsed["duration_sec"] == 1140
        assert parsed["image_url"] == "https://cdn.koolearn.com/ielts/charts/c18-t1-task1.png"

    def test_unrecognized_page_falls_back_to_pending_snapshot_without_data_loss(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_unknown_page_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)

        assert parsed["mode"] == "snapshot"
        assert parsed["status"] == "pending"
        assert parsed["source_url"] == payload["source_url"]
        assert parsed["page_title"] == payload["page_title"]
        assert parsed["skill_hint"] == "listening"

        stored_payload = json.loads(parsed["payload_json"])
        serialized = json.dumps(stored_payload, ensure_ascii=False)
        assert "99.0-beta" in serialized
        assert "新版页面结构已变更" in serialized

    def test_bridge_output_flows_into_structured_capture_parser(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        listening_fixture = json.loads(
            (FIXTURES_DIR / "koolearn_listening_capture.json").read_text(encoding="utf-8")
        )
        api_entry = listening_fixture["network_cache"][0]

        bridge_outcome = _run_bridge_scenario(
            page_url=listening_fixture["source_url"],
            html=html,
            requests=[
                {
                    "transport": "fetch",
                    "url": api_entry["url"],
                    "body": api_entry["body"],
                }
            ],
        )
        parsed = _invoke_parse_capture(bridge_outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 25
        assert parsed["band_score"] == 6.0
        assert len(parsed["items"]) == 40

    def test_ssr_next_data_reading_result_with_test_result_process_vos_parses_single_passage(
        self,
    ) -> None:
        tfng_options = [
            {"label": "TRUE", "value": "A"},
            {"label": "FALSE", "value": "B"},
            {"label": "NOT GIVEN", "value": "C"},
        ]
        tfng_answers = ["B", "B", "C", "A", "A", "B", "A"]
        children: list[dict[str, Any]] = []
        for idx, val in enumerate(tfng_answers, start=1):
            children.append(
                {
                    "questionInfo": {
                        "serialNumber": f"ielts--app_c16_yd_t1_p1__{idx}",
                        "questionType": "reading_single_choice",
                        "question": {
                            "stem": f"<p>{idx} Sample polar bear statement {idx}.</p>",
                            "options": tfng_options,
                            "validation": {"valid_response": {"value": [val]}},
                            "analysis": f"定位词：keyword {idx}<br>文中对应点：Paragraph {idx}",
                            "itemAnalysis": [],
                        },
                    }
                }
            )
        gap_answers = ["violent", "tool", "meat", "photographer", "game", "frustration"]
        children.append(
            {
                "questionInfo": {
                    "serialNumber": "ielts--app_c16_yd_t1_p1__8",
                    "questionType": "reading_gap_filling",
                    "question": {
                        "stem": "<p>Complete the notes {{response}}.</p>",
                        "options": [],
                        "validation": {"valid_response": {"value": gap_answers}},
                        "analysis": "",
                        "itemAnalysis": [f"定位词：gap {i}" for i in range(8, 14)],
                    },
                }
            }
        )
        next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4217", "test": "88991", "source": "order"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4217",
                        "type": "result",
                        "ieltsName": "剑16  Test 1 Passage 1",
                        "category": "read",
                        "questionName": "Test 1 Passage 1",
                        "serialNumber": "ielts--app_c16_yd_t1_p1",
                        "questionType": "reading",
                        "questionIndex": [
                            {"displayName": str(i), "serialNumber": f"ielts--app_c16_yd_t1_p1__{i}", "index": i - 1}
                            for i in range(1, 14)
                        ],
                        "question": {"children": children},
                        "lyric": [{"sortNum": 1, "entext": "Why we need to protect polar bears"}],
                    }
                }
            },
        }
        process_vos = [
            {
                "childQuestionCode": f"ielts--app_c16_yd_t1_p1__{idx}",
                "userAnswer": ["A" if idx == 3 else val],
                "userResults": ["0" if idx == 3 else "1"],
            }
            for idx, val in enumerate(tfng_answers, start=1)
        ]
        process_vos.append(
            {
                "childQuestionCode": "ielts--app_c16_yd_t1_p1__8",
                "userAnswer": gap_answers,
                "userResults": ["1"] * 6,
            }
        )

        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=88991&source=order",
            html="<html><head><title>出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学</title></head><body></body></html>",
            next_data=next_data,
            requests=[
                {
                    "transport": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88991",
                    "body": {
                        "code": 0,
                        "data": {
                            "correctCount": 12,
                            "subQuestionCount": 13,
                            "useTime": 840,
                            "testResultProcessVos": process_vos,
                        },
                    },
                }
            ],
        )

        parsed = _invoke_parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert parsed["test_name"] == "剑16 Test 1 Passage 1"
        assert parsed["raw_score"] == 12
        assert parsed["band_score"] is None
        assert parsed["total_questions"] == 13
        assert parsed["part_breakdown"] == {"p1": 12}
        assert len(parsed["items"]) == 13

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[1]["question_type"] == "tfng"
        assert by_num[1]["correct_answer"] == "FALSE"
        assert by_num[1]["user_answer"] == "FALSE"
        assert by_num[1]["is_correct"] is True
        assert by_num[3]["user_answer"] == "TRUE"
        assert by_num[3]["correct_answer"] == "NOT GIVEN"
        assert by_num[3]["is_correct"] is False
        assert "定位词：keyword 3" in by_num[3]["official_explanation"]
        assert by_num[3]["transcript_excerpt"] == ""
        assert by_num[8]["correct_answer"] == "violent"
        assert "定位词：gap 8" in by_num[8]["official_explanation"]
        assert by_num[8]["transcript_excerpt"] == ""
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=88991&source=order"

    def test_single_passage_two_reading_result_infers_part_two(self) -> None:
        next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4218", "test": "88992"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4218",
                        "type": "result",
                        "ieltsName": "剑16  Test 1 Passage 2",
                        "category": "read",
                        "questionName": "Test 1 Passage 2",
                        "serialNumber": "ielts--app_c16_yd_t1_p2",
                        "questionType": "reading",
                        "questionIndex": [{"displayName": str(i)} for i in range(1, 14)],
                        "question": {
                            "children": [
                                {
                                    "questionInfo": {
                                        "serialNumber": "ielts--app_c16_yd_t1_p2__1",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": "<p>Gap fill</p>",
                                            "validation": {"valid_response": {"value": [f"w{i}" for i in range(1, 14)]}},
                                        },
                                    }
                                }
                            ]
                        },
                    }
                }
            },
        }
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=88992",
            html="<html><head><title>出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT</title></head><body></body></html>",
            next_data=next_data,
            requests=[
                {
                    "transport": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88992",
                    "body": {
                        "code": 0,
                        "data": {
                            "correctCount": 10,
                            "subQuestionCount": 13,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "ielts--app_c16_yd_t1_p2__1",
                                    "userAnswer": [f"w{i}" if i <= 10 else "wrong" for i in range(1, 14)],
                                    "userResults": ["1" if i <= 10 else "0" for i in range(1, 14)],
                                }
                            ],
                        },
                    },
                }
            ],
        )
        parsed = _invoke_parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["test_name"] == "剑16 Test 1 Passage 2"
        assert parsed["raw_score"] == 10
        assert parsed["band_score"] is None
        assert parsed["total_questions"] == 13
        assert parsed["part_breakdown"] == {"p2": 10}
        assert all(item["part"] == 2 for item in parsed["items"])


class TestV5MaterialsGroupsListeningAndMerge:
    def _build_reading_p2_payload(self) -> dict[str, Any]:
        passage_html = (
            "<h2>The Step Pyramid of Djoser</h2>"
            "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt and still hold enormous interest.</p>"
            "<p><strong>B</strong> Before Djoser's reign, tombs were rectangular monuments made of dried clay brick.</p>"
            "<p><strong>C</strong> Djoser was the first king of the Third Dynasty of Egypt and the first to build in stone.</p>"
            "<p><strong>D</strong> The complex in which it was built was the size of a city in ancient Egypt.</p>"
            "<p><strong>E</strong> The burial chamber of the tomb, where the king's body was laid to rest, was dug beneath the base.</p>"
            "<p><strong>F</strong> Unfortunately, all of the precautions and intricate design could not prevent ancient robbers.</p>"
            "<p><strong>G</strong> Egyptologist Miroslav Verner writes that few monuments hold a place in human history as significant.</p>"
        )
        heading_stem = (
            "<p>Questions 14-20 Reading Passage 2 has seven paragraphs, A-G. "
            "Choose the correct heading for each paragraph from the list of headings below.</p>"
            "<p>List of Headings</p>"
            "<p>i The areas and artefacts within the pyramid itself</p>"
            "<p>ii A difficult task for those involved</p>"
            "<p>iii A king who saved his people</p>"
            "<p>iv A single certainty among other less definite facts</p>"
            "<p>v An overview of the external buildings and areas</p>"
            "<p>vi A pyramid design that others copied</p>"
            "<p>vii An idea for changing the design of burial structures</p>"
            "<p>viii An incredible experience despite the few remains</p>"
            "<p>ix The answers to some unexpected questions</p>"
            "<p>14 Paragraph A {{response}}</p>"
            "<p>15 Paragraph B {{response}}</p>"
            "<p>16 Paragraph C {{response}}</p>"
            "<p>17 Paragraph D {{response}}</p>"
            "<p>18 Paragraph E {{response}}</p>"
            "<p>19 Paragraph F {{response}}</p>"
            "<p>20 Paragraph G {{response}}</p>"
        )
        notes_stem = (
            "<p>Questions 21-24 Complete the notes below. Choose ONE WORD ONLY from the passage for each answer.</p>"
            "<p>The Step Pyramid of Djoser</p>"
            "<p>The complex includes a palace and courtyards. 21 {{response}} were used to construct the walls.</p>"
            "<p>A trench surrounded the wall to keep out 22 {{response}}.</p>"
            "<p>Inside the pyramid there were 23 {{response}} carved from stone.</p>"
            "<p>Djoser's 24 {{response}} was never found by archaeologists.</p>"
        )
        multi_mcq_stem = (
            "<p>Questions 25-26 Choose TWO letters, A-E. "
            "Which TWO of the following points does the writer make about King Djoser?</p>"
        )
        multi_mcq_options = [
            {"value": "A", "label": "<p>A Initially he had to be persuaded to build in stone rather than clay.</p>"},
            {"value": "B", "label": "<p>B There is disagreement concerning the length of his reign.</p>"},
            {"value": "C", "label": "<p>C He failed to appreciate Imhotep's part in the design of the Step Pyramid.</p>"},
            {"value": "D", "label": "<p>D A few of his possessions were still in his tomb when archaeologists found it.</p>"},
            {"value": "E", "label": "<p>E He criticised the design and construction of other pyramids in Egypt.</p>"},
        ]
        shared_multi_analysis = (
            "定位词：King Djoser<br>"
            "文中对应点：C段和F段<br>"
            "解题思路：选项A未提及被说服；选项B对应C段关于统治年限存在争议；"
            "选项D对应F段仍有少量陪葬品留存，故正确答案为B和D。"
        )
        next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4218", "test": "90002002", "source": "order"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4218",
                        "type": "result",
                        "ieltsName": "剑16 Test 1 Passage 2",
                        "category": "read",
                        "questionName": "Test 1 Passage 2",
                        "serialNumber": "ielts--app_c16_yd_t1_p2",
                        "questionType": "reading",
                        "questionIndex": [
                            {"displayName": str(q), "index": idx}
                            for idx, q in enumerate(range(14, 27))
                        ],
                        "question": {
                            "stem": passage_html,
                            "children": [
                                {
                                    "questionInfo": {
                                        "serialNumber": "c16_p2_g1",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": heading_stem,
                                            "options": [],
                                            "validation": {"valid_response": {"value": ["iv", "vii", "ii", "v", "i", "viii", "vi"]}},
                                            "analysis": "",
                                            "itemAnalysis": [
                                                f"定位词：Paragraph {ch}<br>文中对应点：{ch}段<br>解题思路：概括{ch}段核心主旨。"
                                                for ch in ["A", "B", "C", "D", "E", "F", "G"]
                                            ],
                                        },
                                    }
                                },
                                {
                                    "questionInfo": {
                                        "serialNumber": "c16_p2_g2",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": notes_stem,
                                            "options": [],
                                            "validation": {"valid_response": {"value": ["stone", "robbers", "vessels", "body"]}},
                                            "analysis": "",
                                            "itemAnalysis": [
                                                "定位词：walls<br>文中对应点：D段第二句<br>解题思路：填原词stone。",
                                                "定位词：trench<br>文中对应点：D段末尾<br>解题思路：填原词robbers。",
                                                "定位词：carved<br>文中对应点：E段<br>解题思路：填原词vessels。",
                                                "定位词：never found<br>文中对应点：F段<br>解题思路：填原词body。",
                                            ],
                                        },
                                    }
                                },
                                {
                                    "questionInfo": {
                                        "serialNumber": "c16_p2_g3",
                                        "questionType": "reading_multi_choice",
                                        "question": {
                                            "stem": multi_mcq_stem,
                                            "options": multi_mcq_options,
                                            "validation": {"valid_response": {"value": ["B", "D"]}},
                                            "analysis": shared_multi_analysis,
                                            "itemAnalysis": [],
                                        },
                                    }
                                },
                            ],
                        },
                    }
                }
            },
        }
        process_vos = [
            {
                "childQuestionCode": "c16_p2_g1",
                "userAnswer": ["vii", "ii", "iii", "v", "i", "viii", "vi"],
                "userResults": ["0", "0", "0", "1", "1", "1", "1"],
            },
            {
                "childQuestionCode": "c16_p2_g2",
                "userAnswer": ["stone", "intruders", "vessels", "body"],
                "userResults": ["1", "0", "1", "1"],
            },
            {
                "childQuestionCode": "c16_p2_g3",
                "userAnswer": ["A", "D"],
                "userResults": ["0", "1"],
            },
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order",
            html="<html><head><title>剑16 Test 1 Passage 2</title></head><body></body></html>",
            next_data=next_data,
            requests=[
                {
                    "transport": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90002002",
                    "body": {
                        "code": 0,
                        "data": {
                            "correctCount": 8,
                            "subQuestionCount": 13,
                            "useTime": 1140,
                            "testResultProcessVos": process_vos,
                        },
                    },
                }
            ],
        )
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 1}
        return outcome["captured"]

    def test_reading_lettered_paragraphs_heading_pool_multi_mcq_and_dedup(self) -> None:
        captured = self._build_reading_p2_payload()
        # Bridge must preserve <p>/<strong> HTML boundaries inside next_data_question.question.stem
        raw_stem = captured["dom"]["next_data_question"]["question"]["stem"]
        assert "<p><strong>A</strong>" in raw_stem
        assert "<p><strong>G</strong>" in raw_stem

        parsed = _invoke_parse_capture(captured)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"

        materials = parsed["materials"]
        assert len(materials) == 1
        mat = materials[0]
        assert mat["part"] == 2
        assert mat["title"] == "The Step Pyramid of Djoser"
        block_ids = [b["id"] for b in mat["content_blocks"]]
        assert block_ids == ["A", "B", "C", "D", "E", "F", "G"]
        assert mat["content_blocks"][0]["label"] == "A"
        assert mat["content_blocks"][0]["text"].startswith("The pyramids are the most famous monuments")

        groups = mat["question_groups"]
        assert len(groups) == 3

        heading_group = groups[0]
        assert heading_group["group_index"] == 0
        assert heading_group["q_start"] == 14
        assert heading_group["q_end"] == 20
        assert heading_group["question_type"] == "heading"
        assert heading_group["allow_reuse"] is False
        assert [opt["key"] for opt in heading_group["options"]] == [
            "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix"
        ]

        notes_group = groups[1]
        assert notes_group["group_index"] == 1
        assert notes_group["question_type"] == "gap_fill"

        multi_group = groups[2]
        assert multi_group["group_index"] == 2
        assert multi_group["q_start"] == 25
        assert multi_group["q_end"] == 26
        assert multi_group["question_type"] == "multi_mcq"
        assert [opt["key"] for opt in multi_group["options"]] == ["A", "B", "C", "D", "E"]

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[14]["question_type"] == "heading"
        assert by_num[14]["group_index"] == 0
        assert "定位词：Paragraph A" in by_num[14]["official_explanation"]
        assert by_num[14]["transcript_excerpt"] == ""

        # Multi-MCQ options preserved on both items; shared official_explanation deduplicated on Q26
        assert by_num[25]["question_type"] == "multi_mcq"
        assert by_num[26]["question_type"] == "multi_mcq"
        assert [opt["key"] for opt in by_num[25]["options"]] == ["A", "B", "C", "D", "E"]
        assert [opt["key"] for opt in by_num[26]["options"]] == ["A", "B", "C", "D", "E"]
        assert "定位词：King Djoser" in by_num[25]["official_explanation"]
        assert by_num[26]["official_explanation"] == ""
        assert by_num[25]["transcript_excerpt"] == ""
        assert by_num[26]["transcript_excerpt"] == ""

    def test_reading_unlettered_paragraphs_word_bank_matching_allow_reuse_and_mcq_options(self) -> None:
        passage_html = (
            "<h2>The future of work</h2>"
            "<p>A recent study reveals how artificial intelligence is reshaping skilled professions across Europe.</p>"
            "<p>Stella Pachidi from Cambridge Judge Business School argues that algorithmic management changes authority.</p>"
            "<p>Hamish Low and Ewan McGaughey emphasize social safety nets and labour law adaptation.</p>"
        )
        mcq_options = [
            {"value": "A", "label": "A Technology replaces every manual role immediately."},
            {"value": "B", "label": "B Workers adapt their expertise alongside algorithms."},
            {"value": "C", "label": "C Managers refuse to adopt software tools."},
            {"value": "D", "label": "D Universities have ended vocational training."},
        ]
        word_bank_stem = (
            "<p>Questions 31-34 Complete the summary using the list of words, A-G, below.</p>"
            "<p>The 'algorithmication' of jobs</p>"
            "<p>Stella Pachidi observed a telecommunications company facing 31 {{response}} to increase sales. "
            "Managers relied on 32 {{response}} rather than human intuition, creating 33 {{response}} among staff "
            "who feared losing 34 {{response}}.</p>"
            "<p>A pressure B information C confidence D autonomy E intuition F anxiety G revenue</p>"
        )
        matching_stem = (
            "<p>Questions 35-40 Look at the following statements and the list of people below. "
            "Match each statement with the correct person, A, B or C. "
            "NB You may use any letter more than once.</p>"
            "<p>List of people</p>"
            "<p>A Stella Pachidi</p>"
            "<p>B Hamish Low</p>"
            "<p>C Ewan McGaughey</p>"
            "<p>35 Greater levels of automation will not result in lower employment. {{response}}</p>"
            "<p>36 There are several reasons why AI is appealing to businesses. {{response}}</p>"
            "<p>37 AI's potential to transform people's lives has parallels with major cultural shifts. {{response}}</p>"
            "<p>38 It is important to be aware of the range of problems that AI causes. {{response}}</p>"
            "<p>39 People are going to follow a less conventional career path than in the past. {{response}}</p>"
            "<p>40 Authorities should take measures to ensure no adequately paid work disappears. {{response}}</p>"
        )
        next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4219", "test": "90002003"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "4219",
                        "type": "result",
                        "ieltsName": "剑16 Test 1 Passage 3",
                        "category": "read",
                        "questionName": "Test 1 Passage 3",
                        "serialNumber": "ielts--app_c16_yd_t1_p3",
                        "questionType": "reading",
                        "questionIndex": [
                            {"displayName": str(q)} for q in [27, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40]
                        ],
                        "question": {
                            "stem": passage_html,
                            "children": [
                                {
                                    "questionInfo": {
                                        "serialNumber": "p3_q27",
                                        "questionType": "reading_single_choice",
                                        "question": {
                                            "stem": "<p>Questions 27-30 Choose the correct letter, A, B, C or D. 27 What is the writer's main point in the first paragraph?</p>",
                                            "options": mcq_options,
                                            "validation": {"valid_response": {"value": ["B"]}},
                                            "analysis": "定位词：first paragraph<br>文中对应点：第一段<br>解题思路：选B。",
                                        },
                                    }
                                },
                                {
                                    "questionInfo": {
                                        "serialNumber": "p3_g2",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": word_bank_stem,
                                            "options": [],
                                            "validation": {"valid_response": {"value": ["A;a;", "B;b;", "F;f;", "D;d;"]}},
                                            "itemAnalysis": [f"定位词：wb {i}" for i in range(31, 35)],
                                        },
                                    }
                                },
                                {
                                    "questionInfo": {
                                        "serialNumber": "p3_g3",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": matching_stem,
                                            "options": [],
                                            "validation": {"valid_response": {"value": ["B;b;", "A;a;", "C;c;", "A;a;", "B;b;", "C;c;"]}},
                                            "itemAnalysis": [f"定位词：match {i}" for i in range(35, 41)],
                                        },
                                    }
                                },
                            ],
                        },
                    }
                }
            },
        }
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4219&test=90002003",
            html="<html><head><title>剑16 Test 1 Passage 3</title></head><body></body></html>",
            next_data=next_data,
            requests=[
                {
                    "transport": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90002003",
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultProcessVos": [
                                {"childQuestionCode": "p3_q27", "userAnswer": ["B"], "userResults": ["1"]},
                                {"childQuestionCode": "p3_g2", "userAnswer": ["A", "B", "C", "D"], "userResults": ["1", "1", "0", "1"]},
                                {"childQuestionCode": "p3_g3", "userAnswer": ["B", "A", "C", "B", "B", "C"], "userResults": ["1", "1", "1", "0", "1", "1"]},
                            ]
                        },
                    },
                }
            ],
        )

        parsed = _invoke_parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        mat = parsed["materials"][0]
        assert mat["part"] == 3
        assert mat["title"] == "The future of work"
        # Unlettered paragraphs must use p1..p3 and NOT strip "A " from "A recent study..."
        assert [b["id"] for b in mat["content_blocks"]] == ["p1", "p2", "p3"]
        assert [b["label"] for b in mat["content_blocks"]] == ["1", "2", "3"]
        assert mat["content_blocks"][0]["text"].startswith("A recent study reveals")

        groups_by_type = {g["question_type"]: g for g in mat["question_groups"]}
        assert set(groups_by_type.keys()) == {"mcq", "summary_word_bank", "matching"}

        wb = groups_by_type["summary_word_bank"]
        assert [o["key"] for o in wb["options"]] == ["A", "B", "C", "D", "E", "F", "G"]
        assert "algorithmication" in wb["shared_stem"]

        matching = groups_by_type["matching"]
        assert matching["allow_reuse"] is True
        assert [o["key"] for o in matching["options"]] == ["A", "B", "C"]
        assert matching["options"][0]["text"] == "Stella Pachidi"

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[27]["question_type"] == "mcq"
        assert [o["key"] for o in by_num[27]["options"]] == ["A", "B", "C", "D"]
        assert by_num[27]["options"][1]["text"] == "Workers adapt their expertise alongside algorithms."
        assert by_num[31]["question_type"] == "summary_word_bank"
        assert by_num[35]["question_type"] == "matching"

    def test_listening_timed_lyric_ms_conversion_large_cap_and_observed_audio_urls(self) -> None:
        # 120 lyric lines (exceeding old 80-item cap) with out-of-order sortNum and millisecond timestamps
        lyric_items = []
        for idx in range(1, 121):
            start_ms = (idx - 1) * 2500
            end_ms = idx * 2500
            lyric_items.append(
                {
                    "sortNum": idx,
                    "entext": f"Listening line {idx} discussing booking details.",
                    "beginTime": start_ms,
                    "finishTime": end_ms,
                    "speaker": "Man" if idx % 2 == 1 else "Woman",
                }
            )
        # Swap first two to verify sortNum ordering is preserved/restored
        lyric_items[0], lyric_items[1] = lyric_items[1], lyric_items[0]

        next_data = {
            "page": "/ielts/listen/result",
            "query": {"id": "9001", "test": "77001"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": "9001",
                        "type": "result",
                        "ieltsName": "剑17 Test 1 Part 1",
                        "category": "listen",
                        "questionName": "Test 1 Part 1",
                        "serialNumber": "ielts--app_c17_tl_t1_p1",
                        "questionType": "listening",
                        "questionIndex": [{"displayName": str(i)} for i in range(1, 11)],
                        "question": {
                            "children": [
                                {
                                    "questionInfo": {
                                        "serialNumber": "c17_tl_p1_g1",
                                        "questionType": "listening_gap_filling",
                                        "question": {
                                            "stem": "<p>Questions 1-10 Complete the notes below.</p>",
                                            "validation": {"valid_response": {"value": [f"ans{i}" for i in range(1, 11)]}},
                                            "itemAnalysis": [f"定位词：l{i}" for i in range(1, 11)],
                                        },
                                    }
                                }
                            ]
                        },
                        "lyric": lyric_items,
                    }
                }
            },
        }
        # Audio URL intentionally omitted from JSON to test passive ResourceTiming + DOM observed_audio_urls fallback
        html = (
            "<html><head><title>剑17 Test 1 Part 1</title></head><body>"
            '<div data-audio-url="https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3"></div>'
            "</body></html>"
        )
        perf_resources = [
            {
                "name": "https://daxue-cos.koocdn.com/ielts/c17_t1_p1_perf.mp3?sign=abc",
                "initiatorType": "audio",
                "startTime": 120.5,
            },
            {
                "name": "https://daxueui-oss.koocdn.com/app.js",
                "initiatorType": "script",
                "startTime": 50.0,
            },
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=9001&test=77001",
            html=html,
            next_data=next_data,
            performance_resources=perf_resources,
            requests=[
                {
                    "transport": "xhr",
                    "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=77001",
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "c17_tl_p1_g1",
                                    "userAnswer": [f"ans{i}" for i in range(1, 11)],
                                    "userResults": ["1"] * 10,
                                }
                            ]
                        },
                    },
                }
            ],
        )
        # Strictly zero extra network calls beyond the single scripted XHR
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 1}

        observed = outcome["captured"]["dom"]["observed_audio_urls"]
        assert "https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3" in observed
        assert "https://daxue-cos.koocdn.com/ielts/c17_t1_p1_perf.mp3?sign=abc" in observed
        assert all("app.js" not in u for u in observed)

        parsed = _invoke_parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=9001&test=77001"
        assert all(item["question_type"] == "gap_fill" for item in parsed["items"])

        assert len(parsed["materials"]) == 1
        mat = parsed["materials"][0]
        assert mat["part"] == 1
        assert mat["audio_url"] == "https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3"
        assert len(mat["content_blocks"]) == 120
        assert mat["content_blocks"][0]["id"] == "s1"
        assert mat["content_blocks"][0]["speaker"] == "Man"
        assert mat["content_blocks"][0]["start_sec"] == 0.0
        assert mat["content_blocks"][0]["end_sec"] == 2.5
        assert mat["content_blocks"][1]["id"] == "s2"
        assert mat["content_blocks"][1]["speaker"] == "Woman"
        assert mat["content_blocks"][1]["start_sec"] == 2.5
        assert mat["content_blocks"][1]["end_sec"] == 5.0
        assert mat["content_blocks"][119]["id"] == "s120"
        assert mat["content_blocks"][119]["end_sec"] == 300.0
        assert mat["audio_duration_sec"] == 300.0

    def test_listening_four_part_full_set_extracts_nested_audio_urls_and_materials(self) -> None:
        parts = []
        result_vos = []
        for p in range(1, 5):
            q_start = (p - 1) * 10 + 1
            part_obj: dict[str, Any] = {
                "part": p,
                "title": f"Part {p}",
                "lyric": [
                    {
                        "sortNum": 1,
                        "entext": f"Part {p} opening transcript line.",
                        "startTime": 0,
                        "endTime": 6000,
                        "role": "Narrator",
                    }
                ],
                "question": {
                    "children": [
                        {
                            "questionInfo": {
                                "serialNumber": f"full_p{p}_g1",
                                "questionType": "listening_gap_filling" if p == 1 else "listening_table",
                                "question": {
                                    "stem": f"<p>Questions {q_start}-{q_start + 9} Fill in the blanks.</p>",
                                    "validation": {"valid_response": {"value": [f"p{p}a{k}" for k in range(1, 11)]}},
                                },
                            }
                        }
                    ]
                },
            }
            if p == 1:
                part_obj["audioUrl"] = "https://chuguo-cos.koocdn.com/ielts/full_p1.mp3"
            elif p == 2:
                part_obj["audioInfo"] = {"url": "https://daxue-cos.koocdn.com/ielts/full_p2.m4a", "duration": 240000}
            elif p == 3:
                part_obj["material"] = {"audioUrl": "https://guonei-cos.koocdn.com/ielts/full_p3.mp3"}
            else:
                part_obj["question"]["stem"] = '<audio src="https://bucket.cos.ap-beijing.myqcloud.com/ielts/full_p4.mp3"></audio>'

            parts.append(part_obj)
            result_vos.append(
                {
                    "childQuestionCode": f"full_p{p}_g1",
                    "userAnswer": [f"p{p}a{k}" for k in range(1, 11)],
                    "userResults": ["1"] * 10,
                }
            )

        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/paper/analysis/listen/?testResultId=55001",
            "page_title": "剑18 Test 2 Listening",
            "skill_hint": "listening",
            "dom": {"title": "剑18 Test 2 Listening", "observed_audio_urls": []},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/paper/mockTest/question/getQuestionInfosByPaperId?paperId=1802",
                    "method": "GET",
                    "status": 200,
                    "body": {"code": 0, "data": parts},
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/paper/mockTest/test/getTestResultInfoByResultId?testResultId=55001",
                    "method": "GET",
                    "status": 200,
                    "body": {"code": 0, "data": {"testResultProcessVos": result_vos}},
                },
            ],
        }

        parsed = _invoke_parse_capture(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["total_questions"] == 40
        assert parsed["band_score"] == 9.0
        assert len(parsed["materials"]) == 4
        assert [m["part"] for m in parsed["materials"]] == [1, 2, 3, 4]
        assert parsed["materials"][0]["audio_url"] == "https://chuguo-cos.koocdn.com/ielts/full_p1.mp3"
        assert parsed["materials"][1]["audio_url"] == "https://daxue-cos.koocdn.com/ielts/full_p2.m4a"
        assert parsed["materials"][1]["audio_duration_sec"] == 240.0
        assert parsed["materials"][2]["audio_url"] == "https://guonei-cos.koocdn.com/ielts/full_p3.mp3"
        assert parsed["materials"][3]["audio_url"] == "https://bucket.cos.ap-beijing.myqcloud.com/ielts/full_p4.mp3"
        assert all(item["question_type"] == "gap_fill" for item in parsed["items"])

    def test_writing_capture_persists_source_url(self) -> None:
        payload = json.loads(
            (FIXTURES_DIR / "koolearn_writing_task1_capture.json").read_text(encoding="utf-8")
        )
        parsed = _invoke_parse_capture(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["source_url"] == payload["source_url"]

    def test_resolve_reading_result_url_rules(self) -> None:
        # 1. Explicit source_url wins immediately
        r1 = _invoke_cli(
            "resolve-reading-result-url",
            {
                "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=9999&test=1111",
                "capture_fingerprint": "koolearn:reading:result:90002002",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097",
            },
        )
        assert r1["url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=9999&test=1111"

        # 2. Legacy backfill reconstruction from fingerprint + clip ?id=...
        r2 = _invoke_cli(
            "resolve-reading-result-url",
            {
                "source_url": "",
                "capture_fingerprint": "koolearn:reading:result:90002002",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            },
        )
        assert r2["url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"

        # 3. Non-reading fingerprint or missing id returns null
        r3 = _invoke_cli(
            "resolve-reading-result-url",
            {
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002002",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4218",
            },
        )
        assert r3["url"] is None

        r4 = _invoke_cli(
            "resolve-reading-result-url",
            {
                "source_url": "",
                "capture_fingerprint": "koolearn:reading:result:90002002",
                "related_clip_source_url": None,
            },
        )
        assert r4["url"] is None

    def test_media_downloader_host_allowlist_and_magic_byte_validation(self) -> None:
        # Strict HTTPS host allowlist
        allowed_cases = [
            ("https://chuguo-cos.koocdn.com/ielts/p1.mp3", True),
            ("https://uploadimg.koolearn.com/chart.png", True),
            ("https://ielts-12500.cos.ap-beijing.myqcloud.com/a.m4a", True),
            ("http://chuguo-cos.koocdn.com/ielts/p1.mp3", False),
            ("https://evil-koocdn.com/ielts/p1.mp3", False),
            ("https://example.com/p1.mp3", False),
        ]
        for url, expected in allowed_cases:
            res = _invoke_cli("media-url-allowed", {"url": url})
            assert res["allowed"] is expected, f"Unexpected allowlist result for {url}"

        # Magic-byte validation for audio & images
        id3_mp3 = b"ID3\x03\x00\x00\x00\x00\x00\x00\x00\x00"
        m4a_ftyp = b"\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00"
        wav_riff = b"RIFF\x24\x00\x00\x00WAVEfmt "
        png_sig = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
        jpg_sig = b"\xff\xd8\xff\xe0\x00\x10JFIF"
        webp_sig = b"RIFF\x20\x00\x00\x00WEBPVP8 "
        html_403 = b"<!DOCTYPE html><html><body>403 Forbidden</body></html>"

        for kind, raw_bytes, expected_valid, expected_ext in [
            ("audio", id3_mp3, True, "mp3"),
            ("audio", m4a_ftyp, True, "m4a"),
            ("audio", wav_riff, True, "wav"),
            ("audio", html_403, False, None),
            ("image", png_sig, True, "png"),
            ("image", jpg_sig, True, "jpg"),
            ("image", webp_sig, True, "webp"),
            ("image", html_403, False, None),
        ]:
            res = _invoke_cli(
                "validate-media-bytes",
                {"kind": kind, "base64": base64.b64encode(raw_bytes).decode("ascii")},
            )
            assert res["valid"] is expected_valid
            assert res["extension"] == expected_ext

    def test_lossless_merge_backfills_materials_and_options_while_preserving_answers_guessed_and_agy(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "merge_backfill.db"
        env = {"IELTS_DB_PATH": str(db_path)}

        # Step 1: Initialize v5.0 schema via DatabaseManager (using practice-logs CLI)
        _invoke_cli("practice-logs", {}, env=env)

        # Step 2: Seed a legacy Cambridge 16 Passage 2 record (no source_url, no practice_materials,
        # broad gap_fill/mcq types, empty options_json, existing user_answer, is_guessed=1, AGY diagnosis)
        conn = sqlite3.connect(str(db_path))
        try:
            cur = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    raw_score, band_score, total_questions, part_breakdown_json,
                    criteria_json, notes, capture_fingerprint, source_url
                )
                VALUES (
                    '2026-12-01', 'reading', 'koolearn', '剑16 Test 1 Passage 2', 19,
                    8, NULL, 13, '{"p2":8}', '{}', 'legacy note',
                    'koolearn:reading:result:90002002', ''
                );
                """
            )
            log_id = cur.lastrowid
            anchor_json = json.dumps(
                {
                    "version": 1,
                    "block_id": "A",
                    "block_label": "Paragraph A",
                    "evidence_quote": "The pyramids are the most famous monuments of ancient Egypt",
                    "paraphrase_pairs": [],
                },
                ensure_ascii=False,
            )
            legacy_rows = [
                (14, "gap_fill", "LEGACY_USER_Q14", "iv", 0, 0, "paraphrase_miss", "原有AGY诊断Q14", anchor_json),
                (17, "gap_fill", "v", "v", 1, 1, "guessed_lucky", "原有蒙对诊断Q17", "{}"),
                (25, "mcq", "LEGACY_USER_Q25", "B", 0, 0, "detail_trap", "原有AGY诊断Q25", "{}"),
                (26, "mcq", "D", "D", 1, 1, "guessed_lucky", "", "{}"),
            ]
            for q_num, q_type, u_ans, c_ans, is_corr, is_g, agy_err, agy_diag, anchor in legacy_rows:
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, question_type, question_text,
                        user_answer, correct_answer, is_correct, is_guessed,
                        transcript_excerpt, auto_error_type, agy_error_type,
                        agy_diagnosis, options_json, official_explanation, evidence_anchor_json
                    )
                    VALUES (?, ?, 2, ?, '', ?, ?, ?, ?, 'legacy excerpt', 'needs_review', ?, ?, '[]', '', ?);
                    """,
                    (log_id, q_num, q_type, u_ans, c_ans, is_corr, is_g, agy_err, agy_diag, anchor),
                )
            conn.commit()
        finally:
            conn.close()

        # Step 3: Re-capture the same reading result via `ielts-cli save-capture`
        captured = self._build_reading_p2_payload()
        save_res = _invoke_cli("save-capture", captured, env=env)
        assert save_res["mode"] == "objective"
        assert save_res["id"] == log_id

        # Step 4: Verify lossless backfill in SQLite
        conn = sqlite3.connect(str(db_path))
        conn.row_factory = sqlite3.Row
        try:
            logs = conn.execute("SELECT * FROM practice_logs").fetchall()
            assert len(logs) == 1
            assert logs[0]["id"] == log_id
            assert logs[0]["source_url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"

            mats = conn.execute("SELECT * FROM practice_materials WHERE log_id = ?", (log_id,)).fetchall()
            assert len(mats) == 1
            assert mats[0]["part"] == 2
            blocks = json.loads(mats[0]["content_blocks_json"])
            assert [b["id"] for b in blocks] == ["A", "B", "C", "D", "E", "F", "G"]
            groups = json.loads(mats[0]["question_groups_json"])
            assert groups[0]["question_type"] == "heading"
            assert len(groups[0]["options"]) == 9

            items = {
                row["q_num"]: dict(row)
                for row in conn.execute("SELECT * FROM question_items WHERE log_id = ?", (log_id,)).fetchall()
            }
            # Q14: user_answer & AGY diagnosis & evidence_anchor_json preserved; type upgraded to heading; official_explanation backfilled
            assert items[14]["user_answer"] == "LEGACY_USER_Q14"
            assert items[14]["agy_error_type"] == "paraphrase_miss"
            assert items[14]["agy_diagnosis"] == "原有AGY诊断Q14"
            assert json.loads(items[14]["evidence_anchor_json"])["block_id"] == "A"
            assert items[14]["question_type"] == "heading"
            assert items[14]["group_index"] == 0
            assert "定位词：Paragraph A" in items[14]["official_explanation"]

            # Q17: monotonic is_guessed=1 preserved even though incoming capture has is_guessed=0
            assert items[17]["is_guessed"] == 1
            assert items[17]["agy_diagnosis"] == "原有蒙对诊断Q17"
            assert items[17]["question_type"] == "heading"

            # Q25 & Q26: user_answer / is_guessed / AGY preserved; mcq upgraded to multi_mcq; options_json backfilled
            assert items[25]["user_answer"] == "LEGACY_USER_Q25"
            assert items[25]["agy_error_type"] == "detail_trap"
            assert items[25]["agy_diagnosis"] == "原有AGY诊断Q25"
            assert items[25]["question_type"] == "multi_mcq"
            assert [o["key"] for o in json.loads(items[25]["options_json"])] == ["A", "B", "C", "D", "E"]
            assert "定位词：King Djoser" in items[25]["official_explanation"]

            assert items[26]["is_guessed"] == 1
            assert items[26]["question_type"] == "multi_mcq"
            assert [o["key"] for o in json.loads(items[26]["options_json"])] == ["A", "B", "C", "D", "E"]
            assert items[26]["official_explanation"] == ""
        finally:
            conn.close()

    def test_resolve_objective_result_url_reading_listening_and_sibling_stride(self) -> None:
        # 1. Explicit source_url always wins for both reading and listening
        r_explicit = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=9999&test=1234",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": [],
            },
        )
        assert r_explicit["url"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=9999&test=1234"

        # 2. Direct clip URL reconstruction for Reading & Listening
        r_read = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "reading",
                "test_name": "剑16 Test 1 Passage 2",
                "source_url": "",
                "capture_fingerprint": "koolearn:reading:result:90002002",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            },
        )
        assert r_read["url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"

        r_listen = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 2",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002005",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&label=1092&source=order",
            },
        )
        assert r_listen["url"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90002005&source=order"

        # 3. Listening sibling-stride Part 1 inference (Part 2=4201, Part 3=4202, Part 4=4203 -> Part 1=4200)
        c16_listening_siblings = [
            {
                "source_test": "剑16 Test 1 Part 2",
                "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&label=1092&source=order",
            },
            {
                "source_test": "剑16 Test 1 Part 3",
                "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202&label=1092&source=order",
            },
            {
                "source_test": "剑16 Test 1 Part 4",
                "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4203&label=1092&source=order",
            },
        ]
        r_p1 = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": c16_listening_siblings,
            },
        )
        assert r_p1["url"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=4200&test=90002004&source=order"

        # 4. Reading sibling-stride Passage 1 inference (Passage 2=4218, Passage 3=4219 -> Passage 1=4217)
        r_read_p1 = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "reading",
                "test_name": "剑16 Test 1 Passage 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:reading:result:90002001",
                "related_clip_source_url": None,
                "sibling_clip_entries": [
                    {
                        "source_test": "剑16 Test 1 Passage 2",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
                    },
                    {
                        "source_test": "剑16 Test 1 Passage 3",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4219&label=1097&source=order",
                    },
                ],
            },
        )
        assert r_read_p1["url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001&source=order"

        # 5. Rejection: fewer than 2 distinct sibling parts
        r_one_sibling = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": [c16_listening_siblings[0]],
            },
        )
        assert r_one_sibling["url"] is None

        # 6. Rejection: non-linear stride (Part 2=4201, Part 3=4205)
        r_nonlinear = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": [
                    {
                        "source_test": "剑16 Test 1 Part 2",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order",
                    },
                    {
                        "source_test": "剑16 Test 1 Part 3",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4205&source=order",
                    },
                ],
            },
        )
        assert r_nonlinear["url"] is None

        # 7. Rejection: 3 siblings where one breaks +1 stride
        r_broken_third = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": [
                    {
                        "source_test": "剑16 Test 1 Part 2",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order",
                    },
                    {
                        "source_test": "剑16 Test 1 Part 3",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202&source=order",
                    },
                    {
                        "source_test": "剑16 Test 1 Part 4",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4210&source=order",
                    },
                ],
            },
        )
        assert r_broken_third["url"] is None

        # 8. Rejection: siblings from different test prefix or mismatched skill fingerprint
        r_diff_prefix = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 1",
                "source_url": "",
                "capture_fingerprint": "koolearn:listening:result:90002004",
                "related_clip_source_url": None,
                "sibling_clip_entries": [
                    {
                        "source_test": "剑16 Test 2 Part 2",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4301&source=order",
                    },
                    {
                        "source_test": "剑16 Test 2 Part 3",
                        "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4302&source=order",
                    },
                ],
            },
        )
        assert r_diff_prefix["url"] is None

        r_skill_mismatch = _invoke_cli(
            "resolve-objective-result-url",
            {
                "skill": "listening",
                "test_name": "剑16 Test 1 Part 2",
                "source_url": "",
                "capture_fingerprint": "koolearn:reading:result:90002005",
                "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order",
            },
        )
        assert r_skill_mismatch["url"] is None

    def test_backfill_candidates_detects_missing_reading_and_listening_materials(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "backfill_candidates.db"
        env = {"IELTS_DB_PATH": str(db_path)}

        # Initialize v5.0 schema via DatabaseManager
        _invoke_cli("practice-logs", {}, env=env)

        # Create one genuine local audio attachment on disk for the complete listening log
        audio_dir = tmp_path / "attachments" / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        present_audio = audio_dir / "present_part4.mp3"
        present_audio.write_bytes(b"ID3\x03\x00\x00\x00\x00\x00\x00")

        conn = sqlite3.connect(str(db_path))
        try:
            # Listening logs inserted BEFORE Reading logs to verify deterministic Reading-first ordering
            logs_to_insert = [
                ("listening", "剑16 Test 1 Part 1", "koolearn:listening:result:90002004", ""),  # missing materials -> NEEDS backfill (stride 4200)
                ("listening", "剑16 Test 1 Part 2", "koolearn:listening:result:90002005", ""),  # blocks only, no audio -> NEEDS backfill
                ("listening", "剑16 Test 1 Part 3", "koolearn:listening:result:90002008", ""),  # blocks + missing audio file on disk -> NEEDS backfill
                ("listening", "剑16 Test 1 Part 4", "koolearn:listening:result:90002010", ""),  # blocks + existing local audio -> COMPLETE
                ("reading", "剑16 Test 1 Passage 1", "koolearn:reading:result:90002001", ""),   # no materials -> NEEDS backfill
                ("reading", "剑16 Test 1 Passage 2", "koolearn:reading:result:90002002", ""),   # empty [] blocks -> NEEDS backfill
                ("reading", "剑16 Test 1 Passage 3", "koolearn:reading:result:90002003", ""),   # non-empty blocks -> COMPLETE
            ]
            ids: dict[str, int] = {}
            for skill, name, fp, url in logs_to_insert:
                cur = conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, raw_score,
                        total_questions, capture_fingerprint, source_url
                    )
                    VALUES ('2026-12-01', ?, 'koolearn', ?, 8, 10, ?, ?);
                    """,
                    (skill, name, fp, url),
                )
                ids[name] = int(cur.lastrowid)

            sample_blocks = json.dumps([{"id": "A", "label": "A", "text": "Sample source content."}], ensure_ascii=False)
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES (?, 2, 'Part 2', ?, '');
                """,
                (ids["剑16 Test 1 Part 2"], sample_blocks),
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES (?, 3, 'Part 3', ?, 'attachments/audio/missing_part3.mp3');
                """,
                (ids["剑16 Test 1 Part 3"], sample_blocks),
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES (?, 4, 'Part 4', ?, 'attachments/audio/present_part4.mp3');
                """,
                (ids["剑16 Test 1 Part 4"], sample_blocks),
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 2, 'Passage 2', '[]');
                """,
                (ids["剑16 Test 1 Passage 2"],),
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 3, 'Passage 3', ?);
                """,
                (ids["剑16 Test 1 Passage 3"], sample_blocks),
            )

            # Seed clips (no clip for Listening Part 1 to test sibling-stride inference from DB!)
            clips = [
                ("reading", "剑16 Test 1 Passage 1", "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&source=order"),
                ("reading", "剑16 Test 1 Passage 2", "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&source=order"),
                ("listening", "剑16 Test 1 Part 2", "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order"),
                ("listening", "剑16 Test 1 Part 3", "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202&source=order"),
                ("listening", "剑16 Test 1 Part 4", "https://liuxue.koolearn.com/ielts/listen/answer/?id=4203&source=order"),
            ]
            for idx, (skill, source_test, source_url) in enumerate(clips, start=1):
                conn.execute(
                    """
                    INSERT INTO study_clips (
                        selected_text, context_sentence, highlight_start, highlight_end,
                        skill, source_test, source_url
                    )
                    VALUES (?, ?, 0, 4, ?, ?, ?);
                    """,
                    (f"term{idx}", f"term{idx} in context sentence.", skill, source_test, source_url),
                )
            conn.commit()
        finally:
            conn.close()

        all_res = _invoke_cli("backfill-candidates", {}, env=env)
        assert all_res["count"] == 5
        assert [row["test_name"] for row in all_res["logs"]] == [
            "剑16 Test 1 Passage 1",
            "剑16 Test 1 Passage 2",
            "剑16 Test 1 Part 1",
            "剑16 Test 1 Part 2",
            "剑16 Test 1 Part 3",
        ]
        by_name = {row["test_name"]: row["resolved_url"] for row in all_res["logs"]}
        assert by_name["剑16 Test 1 Passage 1"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001&source=order"
        assert by_name["剑16 Test 1 Passage 2"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"
        assert by_name["剑16 Test 1 Part 1"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=4200&test=90002004&source=order"
        assert by_name["剑16 Test 1 Part 2"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90002005&source=order"
        assert by_name["剑16 Test 1 Part 3"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=90002008&source=order"

        reading_only = _invoke_cli("backfill-candidates", {"skill": "reading"}, env=env)
        assert reading_only["count"] == 2
        assert all(row["skill"] == "reading" for row in reading_only["logs"])

        listening_only = _invoke_cli("backfill-candidates", {"skill": "listening"}, env=env)
        assert listening_only["count"] == 3
        assert all(row["skill"] == "listening" for row in listening_only["logs"])

    def _run_swift_data_harness(self, tmp_path: Path, swift_code: str, stdin_payload: dict[str, Any]) -> dict[str, Any]:
        build_dir = CLI_BIN.parent
        assert (build_dir / "IELTSData.swiftmodule").exists(), f"IELTSData.swiftmodule missing in {build_dir}"
        src = tmp_path / "harness.swift"
        exe = tmp_path / "harness"
        src.write_text(swift_code, encoding="utf-8")
        compile_res = subprocess.run(
            ["swiftc", "-I", str(build_dir), "-L", str(build_dir), "-lIELTSData", "-lsqlite3", str(src), "-o", str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert compile_res.returncode == 0, f"swiftc failed:\n{compile_res.stderr}"
        run_res = subprocess.run(
            [str(exe)],
            input=json.dumps(stdin_payload),
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert run_res.returncode == 0, f"Swift harness failed:\nstdout={run_res.stdout}\nstderr={run_res.stderr}"
        return json.loads(run_res.stdout)

    def _parse_single_reading_passage_html(self, *, part: int, test_name: str, passage_html: str) -> dict[str, Any]:
        next_data = {
            "page": "/ielts/read/result",
            "query": {"id": f"421{part}", "test": f"9900{part}"},
            "props": {
                "pageProps": {
                    "question": {
                        "id": f"421{part}",
                        "type": "result",
                        "ieltsName": test_name,
                        "category": "read",
                        "questionName": f"Test 1 Passage {part}",
                        "serialNumber": f"ielts--app_c16_yd_t1_p{part}",
                        "questionType": "reading",
                        "questionIndex": [{"displayName": "1"}],
                        "question": {
                            "stem": passage_html,
                            "children": [
                                {
                                    "questionInfo": {
                                        "serialNumber": f"p{part}_q1",
                                        "questionType": "reading_gap_filling",
                                        "question": {
                                            "stem": "<p>1 Complete with {{response}}.</p>",
                                            "validation": {"valid_response": {"value": ["answer"]}},
                                        },
                                    }
                                }
                            ],
                        },
                    }
                }
            },
        }
        outcome = _run_bridge_scenario(
            page_url=f"https://liuxue.koolearn.com/ielts/read/result/?id=421{part}&test=9900{part}",
            html=f"<html><head><title>{test_name}</title></head><body></body></html>",
            next_data=next_data,
            requests=[
                {
                    "transport": "xhr",
                    "url": f"/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9900{part}",
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultProcessVos": [
                                {"childQuestionCode": f"p{part}_q1", "userAnswer": ["answer"], "userResults": ["1"]}
                            ]
                        },
                    },
                }
            ],
        )
        parsed = _invoke_parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert len(parsed["materials"]) == 1
        return parsed["materials"][0]

    def test_reading_capture_strips_passage_headers_and_aligns_paragraphs(self) -> None:
        # 1. Passage 1: <h2>Passage1</h2> + <p>Why we need to protect polar bears</p> + 8 body paragraphs
        p1_html = (
            "<h2>Passage1</h2>"
            "<p>Why we need to protect polar bears</p>"
            "<p>Polar bears are being increasingly threatened by the effects of climate change, but their disappearance could have far-reaching consequences.</p>"
            "<p>A 2014 study by Shi Ping Liu and colleagues sheds light on this mystery.</p>"
            "<p>The genome of the polar bear may also provide the solution for osteoporosis.</p>"
            "<p>Physiologists Alanda Lennox and Allen Goodship found an explanation for this paradox in 2008.</p>"
            "<p>The medical benefits of the polar bear for humanity certainly have their importance.</p>"
            "<p>In other studies, such as one by Alison Ames in 2008, polar bears showed deliberate manipulation.</p>"
            "<p>As for emotions, many bears have been seen to hit out at ice and snow out of frustration.</p>"
            "<p>If climate change were to lead to their extinction, this would mean a major loss.</p>"
        )
        mat1 = self._parse_single_reading_passage_html(
            part=1, test_name="剑16 Test 1 Passage 1", passage_html=p1_html
        )
        assert mat1["title"] == "Why we need to protect polar bears"
        assert mat1["subtitle"] == ""
        assert [b["id"] for b in mat1["content_blocks"]] == [f"p{i}" for i in range(1, 9)]
        assert [b["label"] for b in mat1["content_blocks"]] == [str(i) for i in range(1, 9)]
        assert mat1["content_blocks"][0]["text"].startswith("Polar bears are being increasingly threatened")
        assert mat1["content_blocks"][1]["text"].startswith("A 2014 study by Shi Ping Liu")
        assert all("Passage1" not in b["text"] for b in mat1["content_blocks"])

        # 2. Passage 2: <p>Passage2</p> + <p>The Step Pyramid of Djoser</p> + lettered A..G (zero p0 leak)
        p2_html = (
            "<p>Passage2</p>"
            "<p>The Step Pyramid of Djoser</p>"
            "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt.</p>"
            "<p><strong>B</strong> Djoser was the first king of the Third Dynasty of Egypt.</p>"
            "<p><strong>C</strong> The Step Pyramid has been thoroughly examined over the last century.</p>"
            "<p><strong>D</strong> When finally completed, the Step Pyramid rose 62 meters high.</p>"
            "<p><strong>E</strong> The burial chamber of the tomb was dug beneath the base.</p>"
            "<p><strong>F</strong> Unfortunately, all of the precautions could not prevent ancient robbers.</p>"
            "<p><strong>G</strong> Egyptologist Miroslav Verner writes about its significance.</p>"
        )
        mat2 = self._parse_single_reading_passage_html(
            part=2, test_name="剑16 Test 1 Passage 2", passage_html=p2_html
        )
        assert mat2["title"] == "The Step Pyramid of Djoser"
        assert mat2["subtitle"] == ""
        assert [b["id"] for b in mat2["content_blocks"]] == ["A", "B", "C", "D", "E", "F", "G"]
        assert [b["label"] for b in mat2["content_blocks"]] == ["A", "B", "C", "D", "E", "F", "G"]
        assert mat2["content_blocks"][0]["text"].startswith("The pyramids are the most famous monuments")

        # 2b. Lettered passage with optional subtitle right before A
        p2_sub_html = (
            "<p>READING PASSAGE 2</p>"
            "<p>The Step Pyramid of Djoser</p>"
            "<p>How ancient builders created Egypt's first stone monument.</p>"
            "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt.</p>"
            "<p><strong>B</strong> Djoser was the first king of the Third Dynasty of Egypt.</p>"
        )
        mat2_sub = self._parse_single_reading_passage_html(
            part=2, test_name="剑16 Test 1 Passage 2", passage_html=p2_sub_html
        )
        assert mat2_sub["title"] == "The Step Pyramid of Djoser"
        assert mat2_sub["subtitle"] == "How ancient builders created Egypt's first stone monument."
        assert [b["id"] for b in mat2_sub["content_blocks"]] == ["A", "B"]

        # 3. Passage 3: <p>Passage3</p> + <p>The future of work</p> + unlettered body paragraphs
        p3_html = (
            "<p>Passage3</p>"
            "<p>The future of work</p>"
            "<p>According to a leading business consultancy, 3-14% of the global workforce will need to switch occupations.</p>"
            "<p>Dr Stella Pachidi from Cambridge Judge Business School believes fundamental changes are happening.</p>"
            "<p>In many cases, they can outperform humans, says Pachidi.</p>"
            "<p>But these enhancements are not without consequences, says Pachidi.</p>"
            "<p>Another issue is the extent to which the technology controls the workforce.</p>"
        )
        mat3 = self._parse_single_reading_passage_html(
            part=3, test_name="剑16 Test 1 Passage 3", passage_html=p3_html
        )
        assert mat3["title"] == "The future of work"
        assert mat3["subtitle"] == ""
        assert [b["id"] for b in mat3["content_blocks"]] == ["p1", "p2", "p3", "p4", "p5"]
        assert [b["label"] for b in mat3["content_blocks"]] == ["1", "2", "3", "4", "5"]
        assert mat3["content_blocks"][0]["text"].startswith("According to a leading business consultancy")
        assert mat3["content_blocks"][1]["text"].startswith("Dr Stella Pachidi")
        assert mat3["content_blocks"][4]["text"].startswith("Another issue is the extent")

        # 4. Short question title ("Why do we sleep?")
        q_title_html = (
            "<p>Reading Passage 1</p>"
            "<p>Why do we sleep?</p>"
            "<p>Sleep plays a vital role in memory consolidation and physical recovery across species.</p>"
            "<p>Recent laboratory experiments demonstrate how circadian rhythms regulate alertness.</p>"
        )
        mat_q = self._parse_single_reading_passage_html(
            part=1, test_name="Reading Question Title", passage_html=q_title_html
        )
        assert mat_q["title"] == "Why do we sleep?"
        assert [b["id"] for b in mat_q["content_blocks"]] == ["p1", "p2"]
        assert mat_q["content_blocks"][0]["text"].startswith("Sleep plays a vital role")

    def test_legacy_normalize_reading_material_and_mcq_group_recovery(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

struct LegacyMatInput: Decodable {
    let part: Int
    let title: String
    let subtitle: String
    let blocks: [ContentBlock]
}

struct Input: Decodable {
    let materials: [LegacyMatInput]
}

struct NormalizedMatOut: Encodable {
    let part: Int
    let title: String
    let subtitle: String
    let blockIds: [String]
    let blockLabels: [String]
    let firstText: String
    let idempotent: Bool
}

struct Output: Encodable {
    let normalized: [NormalizedMatOut]
    let singleMcqGroupType: String
    let multiMcqGroupType: String
}

let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
var normalizedOut: [NormalizedMatOut] = []
for m in input.materials {
    let rawMat = PracticeMaterial(
        id: 1, logId: 1, part: m.part, title: m.title, subtitle: m.subtitle, contentBlocks: m.blocks
    )
    let once = LegacyReviewRecovery.normalizeReadingMaterial(rawMat)
    let twice = LegacyReviewRecovery.normalizeReadingMaterial(once)
    normalizedOut.append(
        NormalizedMatOut(
            part: once.part,
            title: once.title,
            subtitle: once.subtitle,
            blockIds: once.contentBlocks.map(\.id),
            blockLabels: once.contentBlocks.map(\.label),
            firstText: once.contentBlocks.first?.text ?? "",
            idempotent: once == twice
        )
    )
}

// Verify stored single-choice MCQ group (Q27-Q30 with distinct prompts) stays "mcq"
let singleMcqItems = (27...30).map { q in
    QuestionItem(
        id: Int64(q), logId: 4, qNum: q, part: 3, questionType: "mcq",
        questionText: "\(q) Distinct question stem number \(q)?",
        userAnswer: "A", correctAnswer: "B", isCorrect: false, isGuessed: false,
        transcriptExcerpt: "", autoErrorType: "", agyErrorType: "", agyDiagnosis: "",
        createdAt: "", groupIndex: 0
    )
}
let singleMcqMat = PracticeMaterial(
    id: 1, logId: 4, part: 3,
    questionGroups: [
        QuestionGroup(groupIndex: 0, qStart: 27, qEnd: 30, questionType: "mcq", instruction: "Questions 27-30 Choose the correct letter, A, B, C or D.")
    ]
)
let singleBundle = LegacyReviewRecovery.recoverGroups(for: singleMcqItems, existingMaterials: [singleMcqMat])

// Verify stored multi-MCQ group (Q25-Q26 sharing one prompt) resolves as "multi_mcq"
let multiPrompt = "Questions 25-26 Choose TWO letters, A-E. Which TWO points does the writer make?"
let multiMcqItems = [25, 26].map { q in
    QuestionItem(
        id: Int64(q), logId: 3, qNum: q, part: 2, questionType: "mcq",
        questionText: multiPrompt,
        userAnswer: "A", correctAnswer: "B", isCorrect: false, isGuessed: false,
        transcriptExcerpt: "", autoErrorType: "", agyErrorType: "", agyDiagnosis: "",
        createdAt: "", groupIndex: 0
    )
}
let multiMcqMat = PracticeMaterial(
    id: 2, logId: 3, part: 2,
    questionGroups: [
        QuestionGroup(groupIndex: 0, qStart: 25, qEnd: 26, questionType: "mcq", instruction: "Questions 25-26 Choose TWO letters, A-E.", sharedStem: "Which TWO points does the writer make?")
    ]
)
let multiBundle = LegacyReviewRecovery.recoverGroups(for: multiMcqItems, existingMaterials: [multiMcqMat])

let out = Output(
    normalized: normalizedOut,
    singleMcqGroupType: singleBundle.groups.first?.questionType ?? "",
    multiMcqGroupType: multiBundle.groups.first?.questionType ?? ""
)
let data = try JSONEncoder().encode(out)
FileHandle.standardOutput.write(data)
"""
        payload = {
            "materials": [
                # Legacy Log 1 shape: title="Passage1", p1=article title, p2..p3=body (+1 shift)
                {
                    "part": 1,
                    "title": "Passage1",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p1", "label": "1", "text": "Why we need to protect polar bears"},
                        {"id": "p2", "label": "2", "text": "Polar bears are being increasingly threatened by the effects of climate change."},
                        {"id": "p3", "label": "3", "text": "A 2014 study by Shi Ping Liu and colleagues sheds light on this mystery."},
                    ],
                },
                # Legacy Log 3 shape: p0="Passage2\n\nThe Step Pyramid of Djoser" before A..G
                {
                    "part": 2,
                    "title": "",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p0", "label": "", "text": "Passage2\n\nThe Step Pyramid of Djoser"},
                        {"id": "A", "label": "A", "text": "The pyramids are the most famous monuments of ancient Egypt."},
                        {"id": "B", "label": "B", "text": "Djoser was the first king of the Third Dynasty of Egypt."},
                        {"id": "C", "label": "C", "text": "The Step Pyramid has been thoroughly examined over the last century."},
                    ],
                },
                # Legacy Log 4 shape: p1="Passage3", p2="The future of work", p3..p4=body (+2 shift)
                {
                    "part": 3,
                    "title": "",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p1", "label": "1", "text": "Passage3"},
                        {"id": "p2", "label": "2", "text": "The future of work"},
                        {"id": "p3", "label": "3", "text": "According to a leading business consultancy, 3-14% of the global workforce will need to switch."},
                        {"id": "p4", "label": "4", "text": "Dr Stella Pachidi from Cambridge Judge Business School believes fundamental changes are happening."},
                    ],
                },
            ]
        }
        res = self._run_swift_data_harness(tmp_path, swift_code, payload)
        mats = res["normalized"]
        assert all(m["idempotent"] is True for m in mats)

        assert mats[0]["title"] == "Why we need to protect polar bears"
        assert mats[0]["blockIds"] == ["p1", "p2"]
        assert mats[0]["blockLabels"] == ["1", "2"]
        assert mats[0]["firstText"].startswith("Polar bears are being increasingly threatened")

        assert mats[1]["title"] == "The Step Pyramid of Djoser"
        assert mats[1]["blockIds"] == ["A", "B", "C"]
        assert mats[1]["blockLabels"] == ["A", "B", "C"]
        assert mats[1]["firstText"].startswith("The pyramids are the most famous monuments")

        assert mats[2]["title"] == "The future of work"
        assert mats[2]["blockIds"] == ["p1", "p2"]
        assert mats[2]["blockLabels"] == ["1", "2"]
        assert mats[2]["firstText"].startswith("According to a leading business consultancy")

        assert res["singleMcqGroupType"] == "mcq"
        assert res["multiMcqGroupType"] == "multi_mcq"

    def test_format_structured_notes_stem_headings_bullets_and_lossless_blanks(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

struct Input: Decodable {
    let stems: [String: String]
}

struct Output: Encodable {
    let results: [String: [NoteStemLine]]
}

let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
var results: [String: [NoteStemLine]] = [:]
for (key, stem) in input.stems {
    results[key] = LegacyReviewRecovery.formatStructuredNotesStem(stem)
}
let data = try JSONEncoder().encode(Output(results: results))
FileHandle.standardOutput.write(data)
"""
        stems = {
            "polar_bears": (
                "Reasons why polar bears should be protected People think of bears as unintelligent and 8 ___. "
                "However, this may not be correct. For example: · In Tennoji Zoo, a bear has been seen using a "
                "branch as a 9 ___. This allowed him to knock down some 10 ___. · A wild polar bear worked out "
                "a method of reaching a platform where a 11 ___ was located. · Polar bears have displayed "
                "behaviour such as conscious manipulation of objects and activity similar to a 12 ___. "
                "Bears may also display emotions. For example: · They may make movements suggesting 13 ___ "
                "if disappointed when hunting. · They may form relationships with other species."
            ),
            "step_pyramid": (
                "The Step Pyramid of Djoser The complex that includes the Step Pyramid and its surroundings "
                "is considered to be as big as an Egyptian 21 ___ of the past. The area outside the pyramid "
                "included accommodation that was occupied by 22 ___, along with many other buildings. "
                "In addition, a long 23 ___ encircled the wall unless visitors knew the 24 ___ of the entrance."
            ),
            "engineering_workshops": (
                "Children's Engineering Workshops Tiny Engineers (ages 4–5) Activities · Create a cover for "
                "an 1 ___ so they can drop it from a height without breaking it. · Take part in a competition "
                "to build the tallest 2 ___. · Make a 3 ___ powered by a balloon. Junior Engineers (ages 6–8) "
                "Activities: · Build model cars, trucks and 4 ___ and learn how to program them so they can move. "
                "· Take part in a competition to build the longest 5 ___ using card and wood. · Create a short "
                "6 ___ with special software. · Build, 7 ___ and program a humanoid robot. Cost for a five-week "
                "block: ￡50 Held on 8 ___ from 10 am to 11 am Location Building 10A, 9 ___ Industrial Estate, "
                "Grasford Plenty of 10 ___ is available."
            ),
            "stoicism": (
                "Stoicism Stoicism is still relevant today because of its 31 ___ appeal. Ancient Stoics "
                "· Stoicism was founded over 2,000 years ago in Greece. · The Stoics' ideas are surprisingly "
                "well known, despite not being intended for 32 ___. Stoic principles · Happiness could be "
                "achieved by leading a virtuous life. · Epictetus said the 33 ___ people make in response "
                "can be controlled. · A Stoic has a different view on experiences others consider as 34 ___. "
                "The influence of Stoicism · George Washington organised a 35 ___ about Cato. · Adam Smith’s "
                "ideas on 36 ___ were influenced by Stoicism. · Cognitive Behaviour Therapy (CBT) - the "
                "treatment for 37 ___ is based on ideas from Stoicism - people learn to base their thinking "
                "on 38 ___. · In business, people benefit by identifying obstacles as 39 ___. Relevance of "
                "Stoicism · It requires a lot of 40 ___ but Stoicism can help people to lead a good life."
            ),
        }
        res = self._run_swift_data_harness(tmp_path, swift_code, {"stems": stems})["results"]

        # 1. Strict lossless blank preservation across EVERY stem
        for key, raw_stem in stems.items():
            lines = res[key]
            assert len(lines) >= 2, f"Expected structured lines for {key}"
            expected_blanks = re.findall(r"\b\d+\s*_{2,}", raw_stem)
            joined = " ".join(line["text"] for line in lines)
            actual_blanks = re.findall(r"\b\d+\s*_{2,}", joined)
            assert actual_blanks == expected_blanks, f"Blank mismatch in {key}: {actual_blanks} != {expected_blanks}"

        # 2. Polar bears: heading + prose + bullets + second intro paragraph
        pb = res["polar_bears"]
        assert pb[0] == {"kind": "heading", "text": "Reasons why polar bears should be protected"}
        assert pb[1]["kind"] == "paragraph" and "8 ___" in pb[1]["text"]
        assert any(line["kind"] == "bullet" and "9 ___" in line["text"] and "10 ___" in line["text"] for line in pb)
        assert any(line["kind"] == "paragraph" and line["text"] == "Bears may also display emotions. For example:" for line in pb)
        assert any(line["kind"] == "bullet" and "13 ___" in line["text"] for line in pb)

        # 3. Step Pyramid: heading + summary paragraph
        sp = res["step_pyramid"]
        assert sp[0] == {"kind": "heading", "text": "The Step Pyramid of Djoser"}
        assert sp[1]["kind"] == "paragraph" and "21 ___" in sp[1]["text"]

        # 4. Engineering Workshops: stacked headings + bullets + intact "10 am to 11 am" + Location heading
        ew = res["engineering_workshops"]
        ew_headings = [line["text"] for line in ew if line["kind"] == "heading"]
        assert "Children's Engineering Workshops" in ew_headings
        assert "Tiny Engineers (ages 4–5)" in ew_headings
        assert "Activities" in ew_headings
        assert "Junior Engineers (ages 6–8)" in ew_headings
        assert "Location" in ew_headings
        assert any(line["kind"] == "paragraph" and "Held on 8 ___ from 10 am to 11 am" == line["text"] for line in ew)

        # 5. Stoicism: all 5 section headings extracted cleanly before their bullets
        st = res["stoicism"]
        st_headings = [line["text"] for line in st if line["kind"] == "heading"]
        assert st_headings == [
            "Stoicism",
            "Ancient Stoics",
            "Stoic principles",
            "The influence of Stoicism",
            "Relevance of Stoicism",
        ]
        st_bullets = [line for line in st if line["kind"] == "bullet"]
        assert len(st_bullets) == 10

    def test_resolve_koolearn_question_root_unions_multipart_get_question_by_code_without_duplicates(
        self,
    ) -> None:
        # 1. Multi-part 4-part Mock Listening union (Parts 1..4 fetched via separate getQuestionByCode calls
        #    plus a duplicate Part 1 entry and an overlapping child code to verify zero question duplication)
        def make_listening_part_entry(part_num: int, ts: str, extra_overlap_child: dict[str, Any] | None = None) -> dict[str, Any]:
            q_start = (part_num - 1) * 10 + 1
            children: list[dict[str, Any]] = []
            if extra_overlap_child is not None:
                children.append(extra_overlap_child)
            for q in range(q_start, q_start + 10):
                children.append(
                    {
                        "questionInfo": {
                            "serialNumber": f"mock1_tl_p{part_num}_q{q}",
                            "questionType": "listening_gap_filling",
                            "question": {
                                "stem": f"<p>{q} Listening prompt {q} {{{{response}}}}.</p>",
                                "validation": {"valid_response": {"value": [f"word{q}"]}},
                            },
                        }
                    }
                )
            return {
                "url": f"https://liuxue.koolearn.com/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p{part_num}",
                "method": "GET",
                "status": 200,
                "timestamp": ts,
                "body": {
                    "code": 0,
                    "data": {
                        "questionInfo": {
                            "id": 9100 + part_num,
                            "category": "listen",
                            "ieltsName": f"剑18 模考1 Part {part_num}",
                            "questionName": f"Part {part_num}",
                            "serialNumber": f"ielts--mock1_tl_p{part_num}",
                            "audioUrl": f"https://chuguo-cos.koocdn.com/ielts/mock1_p{part_num}.mp3",
                            "lyric": [
                                {
                                    "sortNum": 1,
                                    "startTime": 1000,
                                    "endTime": 5000,
                                    "entext": f"SPEAKER: Transcript line for part {part_num}.",
                                }
                            ],
                            "questionIndex": [{"displayName": str(q)} for q in range(q_start, q_start + 10)],
                            "question": {"children": children},
                        }
                    },
                },
            }

        overlap_q1 = {
            "questionInfo": {
                "serialNumber": "mock1_tl_p1_q1",
                "questionType": "listening_gap_filling",
                "question": {
                    "stem": "<p>1 Duplicate Q1 {{response}}.</p>",
                    "validation": {"valid_response": {"value": ["word1"]}},
                },
            }
        }

        result_rows = []
        for part_num in range(1, 5):
            q_start = (part_num - 1) * 10 + 1
            for idx, q in enumerate(range(q_start, q_start + 10)):
                # Get 8 right in each part -> 32/40 total (Band 7.5 in IELTS Listening)
                is_right = idx < 8
                result_rows.append(
                    {
                        "childQuestionCode": f"mock1_tl_p{part_num}_q{q}",
                        "userAnswer": [f"word{q}" if is_right else "wrong"],
                        "userResults": ["1" if is_right else "0"],
                    }
                )

        listening_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/newmock/analysis/listen/?test=55010",
            "page_title": "剑18 模考1 听力解析",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:55010",
            "dom": {
                "title": "剑18 模考1",
                "headings": ["剑18 模考1"],
                "breadcrumbs": [],
                "score_summary": "",
                "text_excerpt": "",
                "question_rows": [],
                "transcripts": [],
                "observed_audio_urls": [],
            },
            "pinned_cache": [],
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55010",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T01:00:00Z",
                    "body": {"code": 0, "data": result_rows},
                },
                # Intentionally out-of-order + duplicate Part 1 + overlapping child in Part 2
                make_listening_part_entry(3, "2026-12-07T01:00:01Z"),
                make_listening_part_entry(1, "2026-12-07T01:00:02Z"),
                make_listening_part_entry(4, "2026-12-07T01:00:03Z"),
                make_listening_part_entry(2, "2026-12-07T01:00:04Z", extra_overlap_child=overlap_q1),
                make_listening_part_entry(1, "2026-12-07T01:00:05Z"),
            ],
        }

        parsed = _invoke_parse_capture(listening_payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑18 模考1"
        assert parsed["total_questions"] == 40
        assert parsed["raw_score"] == 32
        assert parsed["band_score"] == 7.5
        assert parsed["part_breakdown"] == {"p1": 8, "p2": 8, "p3": 8, "p4": 8}

        q_nums = [item["q_num"] for item in parsed["items"]]
        assert q_nums == list(range(1, 41)), f"Expected unique Q1..Q40, got {q_nums}"

        mats = parsed["materials"]
        assert [m["part"] for m in mats] == [1, 2, 3, 4]
        for part_num, mat in enumerate(mats, start=1):
            assert mat["audio_url"] == f"https://chuguo-cos.koocdn.com/ielts/mock1_p{part_num}.mp3"
            assert len(mat["content_blocks"]) >= 1
            assert f"part {part_num}" in mat["content_blocks"][0]["text"]

        # 2. End-to-end JS Bridge -> Swift parser union for 3-passage Mock Reading (/analysis/read/)
        reading_ranges = [(1, 1, 13), (2, 14, 26), (3, 27, 40)]
        bridge_requests: list[dict[str, Any]] = [
            {
                "transport": "fetch",
                "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55011",
                "body": {
                    "code": 0,
                    "data": [
                        {
                            "childQuestionCode": f"mock1_yd_p{p}_q{q}",
                            "userAnswer": [f"read{q}"],
                            "userResults": ["1"],
                        }
                        for p, start_q, end_q in reading_ranges
                        for q in range(start_q, end_q + 1)
                    ],
                },
            }
        ]
        for p, start_q, end_q in reading_ranges:
            bridge_requests.append(
                {
                    "transport": "fetch",
                    "url": f"/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p{p}",
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 9200 + p,
                                "category": "read",
                                "ieltsName": f"剑18 模考1 Passage {p}",
                                "questionName": f"Passage {p}",
                                "serialNumber": f"ielts--mock1_yd_p{p}",
                                "questionIndex": [{"displayName": str(q)} for q in range(start_q, end_q + 1)],
                                "question": {
                                    "stem": (
                                        f"<p>Passage{p}</p>"
                                        f"<p>Passage {p} Article Title</p>"
                                        f"<p>Opening paragraph for passage {p} discussing environmental history in detail.</p>"
                                        f"<p>Second paragraph for passage {p} expanding the empirical findings.</p>"
                                    ),
                                    "children": [
                                        {
                                            "questionInfo": {
                                                "serialNumber": f"mock1_yd_p{p}_q{q}",
                                                "questionType": "reading_gap_filling",
                                                "question": {
                                                    "stem": f"<p>{q} Reading stem {{{{response}}}}.</p>",
                                                    "validation": {"valid_response": {"value": [f"read{q}"]}},
                                                },
                                            }
                                        }
                                        for q in range(start_q, end_q + 1)
                                    ],
                                },
                            }
                        },
                    },
                }
            )

        bridge_outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
            html="<html><head><title>剑18 模考1 阅读解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            requests=bridge_requests,
        )
        parsed_read = _invoke_parse_capture(bridge_outcome["captured"])
        assert parsed_read["mode"] == "structured"
        assert parsed_read["skill"] == "reading"
        assert parsed_read["total_questions"] == 40
        assert parsed_read["raw_score"] == 40
        assert parsed_read["band_score"] == 9.0
        assert parsed_read["part_breakdown"] == {"p1": 13, "p2": 13, "p3": 14}
        assert [m["part"] for m in parsed_read["materials"]] == [1, 2, 3]
        assert [m["title"] for m in parsed_read["materials"]] == [
            "Passage 1 Article Title",
            "Passage 2 Article Title",
            "Passage 3 Article Title",
        ]

    def test_listening_map_preamble_child_expanded_fields_and_hardened_img_attributes(self) -> None:
        # 1. Split-objective payload with:
        #    - Unscored preamble child (`valid_response.value = []`) holding uppercase `<IMG DATA-SRC=... SRC=placeholder>`
        #    - Scored `listening_map` child whose `question.stem` has NO `<img>`, while `child.stem` has unquoted
        #      `<img src=...?v=1&amp;fmt=png/>`, `qInfo.material.stem` has an image, and `qInfo.picUrl` has a direct URL
        #    - VIP junk image filtered out cleanly
        split_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90009001&source=order",
            "page_title": "剑16 Test 1 Part 2 听力解析",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:90009001",
            "dom": {
                "title": "剑16 Test 1 Part 2",
                "headings": ["剑16 Test 1 Part 2"],
                "breadcrumbs": [],
                "score_summary": "",
                "text_excerpt": "",
                "question_rows": [],
                "transcripts": [],
                "observed_audio_urls": [],
            },
            "pinned_cache": [],
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90009001",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:00:00Z",
                    "body": {
                        "code": 0,
                        "data": [
                            {
                                "childQuestionCode": "c16_t1_p2_map",
                                "userAnswer": ["A", "B"],
                                "userResults": ["1", "0"],
                            }
                        ],
                    },
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4201",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:00:01Z",
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4201,
                                "category": "listen",
                                "ieltsName": "剑16 Test 1 Part 2",
                                "questionName": "Part 2",
                                "audioUrl": "https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/audio.mp3",
                                "lyric": [
                                    {
                                        "sortNum": 1,
                                        "startTime": 1000,
                                        "endTime": 6000,
                                        "entext": "SPEAKER: Welcome to Stevenson's site.",
                                    }
                                ],
                                "questionIndex": [{"displayName": "15"}, {"displayName": "16"}],
                                "question": {
                                    "children": [
                                        {
                                            "questionInfo": {
                                                "serialNumber": "c16_t1_p2_preamble",
                                                "questionType": "instruction",
                                                "question": {
                                                    "stem": (
                                                        "<p>Questions 15-16 Label the map below.</p>"
                                                        '<IMG SRC="https://daxue-oss.koocdn.com/static/placeholder.gif" '
                                                        'DATA-SRC="https://daxue-oss.koocdn.com/upload/ti/sardine/plan_preamble.png" />'
                                                        '<IMG SRC="https://daxue-oss.koocdn.com/static/vip-04.png" alt="VIP" />'
                                                    ),
                                                    "validation": {"valid_response": {"value": []}},
                                                },
                                            }
                                        },
                                        {
                                            "stem": (
                                                "<p>Map supplement</p>"
                                                "<img src=https://daxue-oss.koocdn.com/upload/ti/sardine/plan_child.png?v=1&amp;fmt=png/>"
                                            ),
                                            "questionInfo": {
                                                "serialNumber": "c16_t1_p2_map",
                                                "questionType": "listening_map",
                                                "picUrl": "/upload/ti/sardine/plan_direct.png",
                                                "material": {
                                                    "stem": '<IMG src="https://daxue-oss.koocdn.com/upload/ti/sardine/plan_material.png">'
                                                },
                                                "question": {
                                                    "stem": "<p>15 coffee room {{response}} 16 warehouse {{response}}</p>",
                                                    "validation": {"valid_response": {"value": ["A", "C"]}},
                                                },
                                            },
                                        },
                                    ]
                                },
                            }
                        },
                    },
                },
            ],
        }
        parsed = _invoke_parse_capture(split_payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert len(parsed["materials"]) == 1
        groups = parsed["materials"][0]["question_groups"]
        assert len(groups) == 1
        assert groups[0]["question_type"] == "map"
        assert groups[0]["image_urls"] == [
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_preamble.png",
            "https://liuxue.koolearn.com/upload/ti/sardine/plan_direct.png",
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_child.png?v=1&fmt=png",
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_material.png",
        ]

        # 2. Direct objective entry (`parseDirectObjectiveEntry`) extracts `<img data-src>` from `question_text`
        direct_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=4209&test=90009002",
            "page_title": "Direct Map Capture",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:90009002",
            "dom": {"title": "Direct Map Capture", "question_rows": [], "transcripts": [], "observed_audio_urls": []},
            "pinned_cache": [],
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/direct/result",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:01:00Z",
                    "body": {
                        "paperName": "剑16 Test 2 Part 2",
                        "questions": [
                            {
                                "q_num": 15,
                                "part": 2,
                                "question_type": "map",
                                "question_text": (
                                    '<p>Label the map below.</p>'
                                    '<img src="data:image/gif;base64,R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==" '
                                    'data-src="https://daxue-oss.koocdn.com/upload/ti/direct_map.png" />'
                                    "<p>15 Reception ___</p>"
                                ),
                                "user_answer": "B",
                                "correct_answer": "B",
                            },
                            {
                                "q_num": 16,
                                "part": 2,
                                "question_type": "map",
                                "question_text": "<p>16 Library ___</p>",
                                "user_answer": "C",
                                "correct_answer": "D",
                            },
                        ],
                    },
                }
            ],
        }
        parsed_direct = _invoke_parse_capture(direct_payload)
        assert parsed_direct["mode"] == "structured"
        direct_urls = [
            url
            for mat in parsed_direct["materials"]
            for grp in mat.get("question_groups", [])
            for url in (grp.get("image_urls") or [])
        ]
        assert direct_urls == ["https://daxue-oss.koocdn.com/upload/ti/direct_map.png"]

        # 3. DOM objective fallback (`parseDOMObjective`) extracts `<img>` / `image_url` from `question_rows`
        dom_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=4210&test=90009003",
            "page_title": "DOM Map Capture",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:90009003",
            "dom": {
                "title": "剑16 Test 3 Part 2",
                "question_rows": [
                    {
                        "q_num": q,
                        "part": 2,
                        "question_text": (
                            '<p>Label the map below.</p><IMG src=https://daxue-oss.koocdn.com/upload/ti/dom_map.png/>'
                            if q == 11
                            else f"{q} Location {q}"
                        ),
                        "user_answer": "A",
                        "correct_answer": "A",
                    }
                    for q in range(11, 21)
                ],
                "transcripts": [],
                "observed_audio_urls": [],
            },
            "pinned_cache": [],
            "network_cache": [],
        }
        parsed_dom = _invoke_parse_capture(dom_payload)
        assert parsed_dom["mode"] == "structured"
        dom_urls = [
            url
            for mat in parsed_dom["materials"]
            for grp in mat.get("question_groups", [])
            for url in (grp.get("image_urls") or [])
        ]
        assert dom_urls == ["https://daxue-oss.koocdn.com/upload/ti/dom_map.png"]

        # 4. JS bridge proactive discovery handles uppercase `<IMG`, `data-src` over placeholder `src`, and unquoted `src=`
        bridge_probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgePath = process.argv[1];
const mediaMessages = [];
const pageUrl = "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201";
const parsedLoc = new URL(pageUrl);
globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.location = {
  href: parsedLoc.href, origin: parsedLoc.origin, protocol: parsedLoc.protocol,
  host: parsedLoc.host, hostname: parsedLoc.hostname, pathname: parsedLoc.pathname,
  search: parsedLoc.search, hash: parsedLoc.hash, toString() { return this.href; },
};
globalThis.document = {
  title: "剑16 Test 1 Part 2", URL: parsedLoc.href, readyState: "complete",
  documentElement: { innerText: "", textContent: "", outerHTML: "", classList: { add(){}, remove(){}, contains(){ return false; }, toggle(){ return false; } }, querySelector(){ return null; }, querySelectorAll(){ return []; } },
  body: { innerHTML: "", innerText: "", textContent: "", querySelector(){ return null; }, querySelectorAll(){ return []; } },
  querySelector(){ return null; }, querySelectorAll(){ return []; }, getElementById(){ return null; },
  addEventListener(){}, removeEventListener(){},
};
globalThis.webkit = {
  messageHandlers: {
    ieltsWorkbenchMediaDiscovered: {
      postMessage(msg) {
        mediaMessages.push(typeof msg === "string" ? JSON.parse(msg) : msg);
      },
    },
  },
};
globalThis.fetch = (input) => {
  const rawUrl = typeof input === "string" ? input : input.url;
  const abs = new URL(rawUrl, pageUrl).href;
  const payload = {
    code: 0,
    data: {
      questionInfo: {
        question: {
          children: [
            {
              stem: '<IMG SRC="https://daxue-oss.koocdn.com/static/placeholder.gif" DATA-SRC="https://daxue-oss.koocdn.com/upload/ti/bridge_upper_datasrc.png" />',
              describe: '<IMG SRC=https://daxue-oss.koocdn.com/upload/ti/bridge_unquoted.png?a=1&amp;b=2/>',
            },
          ],
        },
      },
    },
  };
  const resp = new Response(JSON.stringify(payload), { status: 200, headers: { "content-type": "application/json" } });
  Object.defineProperty(resp, "url", { value: abs });
  return Promise.resolve(resp);
};
globalThis.XMLHttpRequest = class { open(){} setRequestHeader(){} send(){} addEventListener(){} removeEventListener(){} };
globalThis.addEventListener = () => {};
globalThis.removeEventListener = () => {};
vm.runInThisContext(fs.readFileSync(bridgePath, "utf8"), { filename: bridgePath });
(async () => {
  const r = await window.fetch("/chuguoapi/ielts/question/getQuestionData?id=4201");
  await r.text();
  await new Promise((resolve) => setTimeout(resolve, 30));
  process.stdout.write(JSON.stringify(mediaMessages));
})();
"""
        node_res = subprocess.run(
            ["node", "-e", bridge_probe, str(BRIDGE_JS)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert node_res.returncode == 0, f"Bridge probe failed:\nstdout={node_res.stdout}\nstderr={node_res.stderr}"
        media_msgs = json.loads(node_res.stdout)
        discovered_imgs = [
            entry["url"]
            for msg in media_msgs
            for entry in msg.get("urls", [])
            if entry.get("kind") == "image"
        ]
        assert discovered_imgs == [
            "https://daxue-oss.koocdn.com/upload/ti/bridge_upper_datasrc.png",
            "https://daxue-oss.koocdn.com/upload/ti/bridge_unquoted.png?a=1&b=2",
        ]

    def test_multipart_mock_unions_separate_per_part_result_responses_without_answer_misalignment(
        self, tmp_path: Path
    ) -> None:
        """Stage 3 Item #5:
        Separate per-part getTestResultInfoByResultId responses with out-of-order group codes MUST
        union cleanly without cross-part answer misalignment, and unmatched groups MUST surface diagnostics."""
        p1_answers = [f"p1_ans_{i}" for i in range(1, 11)]
        p1_user = [f"p1_ans_{i}" if i <= 8 else f"p1_wrong_{i}" for i in range(1, 11)]
        p2_answers = [f"p2_ans_{i}" for i in range(11, 21)]
        p2_user = [f"p2_ans_{i}" if i <= 17 else f"p2_wrong_{i}" for i in range(11, 21)]
        p3_answers = [f"p3_ans_{i}" for i in range(21, 26)]

        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/mock/analysis/listen/?id=9001&test=55001",
            "page_title": "剑19 Test 3 Mock Listening",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:55001",
            "dom": {"title": "剑19 Test 3 Mock Listening", "question_rows": [], "transcripts": []},
            "pinned_cache": [],
            "network_cache": [
                # Entry 1 contains Part 2 FIRST (out-of-order) + an orphan result group G-ORPHAN
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=55001&part=2",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultId": 55001,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G-P2",
                                    "userAnswer": json.dumps(p2_user),
                                    "userResults": ["1" if i <= 17 else "0" for i in range(11, 21)],
                                },
                                {
                                    "childQuestionCode": "G-ORPHAN",
                                    "userAnswer": json.dumps(["orphan1"]),
                                    "userResults": ["1"],
                                },
                            ],
                        },
                    },
                },
                # Entry 2 contains Part 1 SEPARATELY
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=55001&part=1",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultId": 55001,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G-P1",
                                    "userAnswer": json.dumps(p1_user),
                                    "userResults": ["1" if i <= 8 else "0" for i in range(1, 11)],
                                }
                            ],
                        },
                    },
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=9001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "questionName": "剑19 Test 3 Mock Listening",
                                "questionType": "listen",
                                "children": [
                                    {
                                        "childQuestionCode": "G-P1",
                                        "part": 1,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part1 Q{i} ___</p>" for i in range(1, 11)),
                                            "validation": {"valid_response": {"value": p1_answers}},
                                        },
                                    },
                                    {
                                        "childQuestionCode": "G-P2",
                                        "part": 2,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part2 Q{i} ___</p>" for i in range(11, 21)),
                                            "validation": {"valid_response": {"value": p2_answers}},
                                        },
                                    },
                                    # Part 3 has no matching result group -> must NEVER steal G-ORPHAN positionally!
                                    {
                                        "childQuestionCode": "G-P3-UNMATCHED",
                                        "part": 3,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part3 Q{i} ___</p>" for i in range(21, 26)),
                                            "validation": {"valid_response": {"value": p3_answers}},
                                        },
                                    },
                                ],
                            }
                        },
                    },
                },
            ],
        }

        parsed = _invoke_parse_capture(payload)
        assert parsed["mode"] == "structured"
        items = parsed["items"]
        assert len(items) == 20, f"Expected 20 matched items (Part 1 + Part 2), got {len(items)}"
        by_q = {item["q_num"]: item for item in items}
        for i in range(1, 11):
            assert by_q[i]["correct_answer"] == f"p1_ans_{i}"
            assert by_q[i]["user_answer"] == (f"p1_ans_{i}" if i <= 8 else f"p1_wrong_{i}")
            assert by_q[i]["is_correct"] is (i <= 8)
        for i in range(11, 21):
            assert by_q[i]["correct_answer"] == f"p2_ans_{i}"
            assert by_q[i]["user_answer"] == (f"p2_ans_{i}" if i <= 17 else f"p2_wrong_{i}")
            assert by_q[i]["is_correct"] is (i <= 17)

        # Also verify exact diagnostic codes via parseWithDiagnostics
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        payload_file = tmp_path / "multipart_union.json"
        payload_file.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        swift_src = tmp_path / "multipart_diag_probe.swift"
        exe = tmp_path / "multipart_diag_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct MultipartDiagProbe {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(payload_file))}))
        let res = KoolearnCaptureParser.parseWithDiagnostics(payloadData: data)
        guard case .objectiveTest(let obj) = res.draft else {{
            fatalError("Expected objectiveTest draft")
        }}
        precondition(obj.items.count == 20, "Expected 20 matched items, got \\(obj.items.count)")
        let codes = Set(res.diagnostics.map(\\.code))
        precondition(codes.contains("dropped_result_group"), "Missing dropped_result_group diagnostic: \\(codes)")
        precondition(codes.contains("unmatched_result_group"), "Missing unmatched_result_group diagnostic: \\(codes)")
        print("OK")
    }}
}}
""",
            encoding="utf-8",
        )
        comp = subprocess.run(
            [
                "swiftc", "-parse-as-library",
                "-I", str(build_dir), "-L", str(build_dir),
                "-lIELTSWeb", "-lIELTSData", "-lsqlite3",
                "-framework", "WebKit", "-framework", "AppKit",
                "-framework", "AVFoundation", "-framework", "SwiftUI",
                str(swift_src), "-o", str(exe),
            ],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=60,
        )
        assert comp.returncode == 0, f"swiftc failed:\n{comp.stderr}"
        run = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=20)
        assert run.returncode == 0 and run.stdout.strip() == "OK", f"Probe failed:\n{run.stdout}\n{run.stderr}"

    def test_band_calculator_error_does_not_drop_structured_objective_draft_to_snapshot(
        self, tmp_path: Path
    ) -> None:
        """Stage 3 Item #6:
        When BandCalculator receives invalid input (e.g. 42 questions exceeding the 40-question IELTS table),
        buildObjectiveDraft MUST preserve the structured objectiveTest + all 42 items with bandScore == nil
        and record a band_calc_failed diagnostic instead of dropping to .snapshot."""
        items_42 = [
            {
                "q_num": i,
                "part": min(4, ((i - 1) // 10) + 1),
                "question_text": f"Question {i} stem",
                "user_answer": "A" if i <= 35 else "B",
                "correct_answer": "A",
            }
            for i in range(1, 43)
        ]
        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=9100&test=56001",
            "page_title": "剑19 Test 4 Full Listening (42Q Anomaly)",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:56001",
            "dom": {
                "title": "剑19 Test 4 Full Listening",
                "question_rows": [],
                "transcripts": [],
            },
            "pinned_cache": [],
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/ielts/listen/result?id=56001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "title": "剑19 Test 4 Full Listening",
                            "items": items_42,
                        },
                    },
                }
            ],
        }

        parsed = _invoke_parse_capture(payload)
        assert parsed["mode"] == "structured", f"Expected structured objectiveTest, got {parsed.get('mode')}"
        assert parsed["skill"] == "listening"
        assert len(parsed["items"]) == 42
        assert parsed["raw_score"] == 35
        assert parsed.get("band_score") is None

        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        payload_file = tmp_path / "band_error_42q.json"
        payload_file.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        swift_src = tmp_path / "band_diag_probe.swift"
        exe = tmp_path / "band_diag_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct BandDiagProbe {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(payload_file))}))
        let res = KoolearnCaptureParser.parseWithDiagnostics(payloadData: data)
        guard case .objectiveTest(let obj) = res.draft else {{
            fatalError("BandCalculator error must NOT drop objectiveTest to snapshot")
        }}
        precondition(obj.items.count == 42, "Expected all 42 items preserved, got \\(obj.items.count)")
        precondition(obj.bandScore == nil, "Expected nil bandScore on 42Q input, got \\(String(describing: obj.bandScore))")
        let codes = Set(res.diagnostics.map(\\.code))
        precondition(codes.contains("band_calc_failed"), "Expected band_calc_failed diagnostic, got \\(codes)")
        print("OK")
    }}
}}
""",
            encoding="utf-8",
        )
        comp = subprocess.run(
            [
                "swiftc", "-parse-as-library",
                "-I", str(build_dir), "-L", str(build_dir),
                "-lIELTSWeb", "-lIELTSData", "-lsqlite3",
                "-framework", "WebKit", "-framework", "AppKit",
                "-framework", "AVFoundation", "-framework", "SwiftUI",
                str(swift_src), "-o", str(exe),
            ],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=60,
        )
        assert comp.returncode == 0, f"swiftc failed:\n{comp.stderr}"
        run = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=20)
        assert run.returncode == 0 and run.stdout.strip() == "OK", f"Probe failed:\n{run.stdout}\n{run.stderr}"
