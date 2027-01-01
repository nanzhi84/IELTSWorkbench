(() => {
  "use strict";

  if (window.__ieltsWorkbenchBridge?.__installed) return;

  const isTopFrame = (() => {
    try {
      if (typeof window === "undefined") return true;
      if (window.top === undefined || window.self === undefined) return true;
      return window.top === window.self;
    } catch (_) {
      return false;
    }
  })();
  if (!isTopFrame) return;

  const MAX_CACHE_ENTRIES = 15, MAX_PINNED_PASSAGES = 4, MAX_PINNED_SLOTS_PER_PASSAGE = 24;
  const MAX_CACHE_TOTAL_BYTES = 16 * 1024 * 1024, MAX_OBSERVED_MEDIA_URLS = 40, MAX_REPORTED_MEDIA_URLS = 500;
  const MAX_PAYLOAD_BYTES = 4 * 1024 * 1024, MAX_POST_MESSAGE_BYTES = 3.5 * 1024 * 1024;
  const MAX_TEXT_EXCERPT_CHARS = 80000, MAX_STEM_HTML_CHARS = 120000, MAX_LYRIC_ITEMS = 1200, MAX_LYRIC_STRING_CHARS = 240000, MAX_CHILDREN_ITEMS = 120;
  const AUTO_CAPTURE_DEBOUNCE_MS = 800, AUTO_CAPTURE_BACKOFF_DELAYS = [1000, 2000, 4000], MAX_INCOMPLETE_RETRIES = AUTO_CAPTURE_BACKOFF_DELAYS.length;
  const RESULT_DOM_OBSERVER_CAP_MS = 10000, RESULT_DOM_OBSERVER_DEBOUNCE_MS = 220;
  const HIGHLIGHT_RESTORE_DEBOUNCE_MS = 220, MAX_HIGHLIGHT_RESTORE_ATTEMPTS = 5;
  const MEDIA_DISCOVERY_HYDRATION_DELAY_MS = 600, SELECTION_DEBOUNCE_MS = 120;
  const LOGIN_OBSERVER_HYDRATION_CAP_MS = 12000, LOGIN_OBSERVER_MODAL_CAP_MS = 120000, LOGIN_OBSERVER_DEBOUNCE_MS = 160;
  const AUTH_CHUGUO_SNIFF_MAX_BYTES = 4096, MAX_STICKY_META_ENTRIES = 24;

  const KOOLEARN_HOSTS = new Set(["ielts.koolearn.com", "liuxue.koolearn.com"]);
  const AUTH_SIGNAL_HOSTS = new Set(["ielts.koolearn.com", "liuxue.koolearn.com", "i.koolearn.com", "login.koolearn.com"]);

  const prefixAll = (pre, list) => list.map((s) => `${pre}${s}`);
  const clsSel = (list) => list.map((s) => `[class*="${s}"]`).join(", ");
  const IGNORED_PATH_PATTERNS = [
    "/api/report/web/action", "/chuguoapi/util/upload/state", "cmp.koolearn.com/api/report", "rumlol.staff.xdf.cn", "/heartbeat",
    "userwordbook", "wordbook", "/dict/", "/dictionary/", "searchword", "queryword", "lookupword",
    ...prefixAll("/chuguoapi/ielts/", [
      "wishing/", "course/", "product/", "navbar/", "ad/", "banner/", "recommend/", "vip/", "user/info", "user/vip",
      "dict/", "word/", "wordbook/", "collect/", "sentence/collect", "label/visitrecord", "question/visitrecord",
      ...prefixAll("recordingwall/", ["list", "play", "support", "report", "upperwall"]),
      ...prefixAll("study/", ["addstudytime", "submitsingleuseranswer", "insertorupdatenote", "startexam", "continuetest"]),
    ]),
    ...prefixAll("/api/", ["coupon/", "promote", "marketing/", "telemetry/", "vip/", "banner/", "recommend/", "dict/", "wordbook/", "collect/"]),
  ];

  const RELEVANT_ENDPOINT_KEYWORDS = [
    "gettestresultinfobyresultid", "getmockreport", "getquestiondata", "getquestionbycode", "getquestioninfosby",
    "getusernotelist", "getlastusernote", "saveusernote", "mywriteanswer", "getieltstreename", "submitoralanswer",
    "recordingwall/studentlist", "recordingwall/getanswerbyresultid", "orderquestionlist", "writing/report",
    "listtestresult", "writemodelessay", "mocktest", "report", "result", "analysis", "question", "paper", "exam", "writing", "essay", "answer",
  ];

  const SINGLE_WORD_ABBREVIATIONS = new Set([
    "dr", "mr", "mrs", "ms", "prof", "st", "sr", "jr", "rev", "gen", "gov", "sen", "rep", "capt", "col", "lt", "sgt",
    "vs", "etc", "fig", "no", "vol", "al", "approx", "dept", "est", "inc", "ltd", "co", "corp",
    "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec", "min", "max", "sec", "hr", "tel", "ext", "pp",
  ]);
  const NON_ENTITY_ROUTE_SLUGS = new Set([
    "answer", "result", "end", "lyric", "index", "list", "practice", "report", "analysis", "detail", "test", "mock", "newmock", "paper", "practical",
  ]);
  const TRACKING_QUERY_PARAMS = new Set([
    "spm", "from", "source", "_t", "ts", "timestamp", "nonce", "ref", "share", "channel", "anchor", "rnd", "_", "fbclid", "gclid", "mc_cid", "mc_eid",
  ]);
  const VOLATILE_QUERY_PARAMS = new Set([
    ...TRACKING_QUERY_PARAMS, "questionno", "tab", "part", "page",
  ]);
  const SPEAKING_VIEW_QUERY_PARAMS = new Set(["test", "test2"]);
  const AUTHORITATIVE_FP_KINDS = new Set(["result", "report", "note", "record", "exam", "attempt"]);

  const RESULT_ID_KEYS = [
    "testResultId", "test_result_id", "resultId", "result_id", "reportId", "report_id",
    "recordId", "record_id", "examId", "exam_id", "attemptId", "attempt_id",
  ];
  const ROUTE_RESULT_ID_KEYS = ["test", ...RESULT_ID_KEYS], REQ_RESULT_ID_KEYS = ROUTE_RESULT_ID_KEYS;
  const ENTITY_ID_KEYS = ["id", "paperId", "questionId"], ENTITY_OR_CODE_KEYS = [...ENTITY_ID_KEYS, "questionCode"];
  const LABEL_ID_KEYS = ["labelId", "lableId", "label"];
  const SPEAKING_CODE_KEYS = [
    "childQuestionCode", "child_question_code", "questionCode", "question_code",
    "serialNumber", "serial_number", "parentQuestionCode", "parent_question_code",
  ];
  const SPEAKING_QUERY_CODE_KEYS = ["childQuestionCode", "questionCode", "parentQuestionCode"];
  const ESSAY_TEXT_KEYS = ["essayContent", "essay_content", "content", "essayText", "essay_text", "userAnswer", "user_answer", "essay", "answer"];
  const RE_WS = /\s+/g, RE_WS_CHAR = /\s/, RE_NBSP = /\u00A0/g, RE_ZERO_WIDTH = /[\u200B-\u200D\uFEFF\u00AD]/g;
  const RE_CR = /\r\n?/g, RE_HSPACE = /[ \t\f\v]+/g, RE_NL_PAD = / *\n */g, RE_MULTI_NL = /\n{3,}/g;
  const RE_DIGITS_ONLY = /^\d+$/, RE_TRAILING_SLASH = /\/+$/, RE_EXT_SUFFIX = /\.(?:html\.json|json|html)$/i;
  const RE_NEXT_DATA_PREFIX = /^\/_next\/data\/[^/]+(?=\/|$)/i, RE_HTML_TAG = /<[^>]+>/g, RE_AMP_ENT = /&amp;/gi;
  const RE_SCRIPT_STYLE_BLOCK = /<(?:script|style|noscript|template)\b[\s\S]*?<\/(?:script|style|noscript|template)>/gi;
  const RE_BR_TAG = /<br\s*\/?>/gi, RE_CLOSE_BLOCK_PARA = /<\/(?:p|div|li|h[1-6]|blockquote|tr|section|article)>/gi;
  const RE_CLOSE_BLOCK_LINE = /<\/(?:p|div|li|h[1-6]|blockquote|tr)>/gi;
  const RE_INLINE_FMT_TAG = /<\/?(?:strong|b|em|i|u|span|sub|sup|mark|font|a|small)\b[^>]*>/gi;
  const RE_RICH_PARA_HINT = /<(?:p|div|br|li|h[1-6]|blockquote|section|article|span|strong|em|b|i|u|font|pre)\b/i;
  const RE_RICH_LINE_HINT = /<(?:p|div|br|li|h[1-6]|blockquote)\b/i;
  const RE_AUDIO_EXT = /\.(mp3|m4a|aac|wav|ogg)(\?|#|$)/i;
  const RE_NON_AUDIO_EXT = /\.(mp4|webm|mov|m3u8|ts|vtt|png|jpe?g|gif|webp|svg|css|js)(\?|#|$)/i;
  const RE_VIDEO_EXT = /\.(?:mp4|webm|mov|m3u8)(\?|#|$)/i;
  const RE_IMG_ALT_JUNK = /\balt\s*=\s*[\x22\x27][^\x22\x27]*(?:vip|会员|二维码|扫码|icon|logo)[^\x22\x27]*[\x22\x27]/i;
  const RE_SPEAK_MODEL_CLS = /style_model-answer|model[_-]answer|sample[_-]audio/i;
  const RE_SPEAK_RECORD_LIST_CLS = /style_record-list__|record-list__/i;
  const RE_SPEAK_ALLOWED_CLS = /style_question-header__|style_stem-audio__|style_recorded__/i;
  const RE_SPEAK_RECORDED_CLS = /style_recorded__|style_record-list__|record-list__/i;
  const RE_SPEAK_PROMPT_CLS = /style_question-header__|style_stem-audio__/i, RE_SPEAK_TS = /ieltsrecord_(\d{13})\b/i;
  const RE_INLINE_STYLE_HIDDEN = /(?:^|[\s;])(?:display\s*:\s*none|visibility\s*:\s*hidden)\b/;
  const RE_INLINE_STYLE_OPACITY_ZERO = /(?:^|;)\s*opacity\s*:\s*0(?:\.0+)?\s*(?:;|$)/;
  const RE_ANS_CN_PREFIX = /^(?:正确|参考|标准|官方)?答案\s*[:：]\s*/i, RE_ANS_EN_PREFIX = /^(?:correct|official|standard)\s*answer\s*[:：]\s*/i;
  const RE_WRITE_CODE_1 = /(?:剑(?:桥)?(?:雅(?:思)?)?\s*\d+\s+)?(?:ielts[-_]+(?:app[-_]+)?)?\bC0*(\d{1,2})[-_\s]+(?:(?:xz|writ(?:e|ing))[-_\s]+)?T0*(\d{1,2})[-_\s]+(?:Task\s*|T)([12])\b/gi;
  const RE_WRITE_CODE_2 = /(?:^|[\s/])ielts[-_]+(?:app[-_]+)?c0*(\d{1,2})[-_\s]+(?:(?:xz|writ(?:e|ing))[-_\s]+)?t0*(\d{1,2})[-_\s]+(?:task\s*|t)([12])(?=$|[^a-z0-9])/gi;
  const RE_DUP_TASK_LEAD = /^Task\s*([12])\s+(剑\d+\s+Test\s+\d+\s+Task\s+\1)\b/i;
  const RE_TIMING_PREFIX = /^you\s+should\s+spend\s+about\s+\d+\s+minutes?\s+on\s+this\s+task\.?\s*/i;
  const RE_ENTITY_NAMED = /&(nbsp|hellip|mdash|ndash|rsquo|lsquo|rdquo|ldquo|lt|gt|quot|apos);/gi;
  const RE_ENTITY_DEC = /&#(\d+);/g, RE_ENTITY_HEX = /&#x([0-9a-f]+);/gi;
  const RE_OBJ_PATH_RESULT = /\/ielts\/(listen|read)\/(?:result|report|analysis|detail)\/([a-zA-Z0-9_-]+)(?:\.(?:html|json))?(?:\/|$)/i;
  const RE_WRITE_PATH_REPORT = /\/write\/report\/([a-zA-Z0-9_-]+)/i;
  const RE_HTML_ATTR = /(?:^|\s)([a-zA-Z0-9_:-]+)(?:\s*=\s*(?:\x22([^\x22]*)\x22|\x27([^\x27]*)\x27|([^\s\x22\x27=<>\x60/]+)))?/g;
  const RE_HTML_OPEN_CLOSE_TAG = /<(\/?)([a-z0-9]+)\b((?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^>\x22\x27])*)>/gi;
  const RE_AUDIO_SRC_TAG = /<(?:audio|source)\b[^>]*\bsrc\s*=\s*[\x22\x27]([^\x22\x27]+)[\x22\x27]/gi;
  const RE_IMG_TAG = /<\s*img\b[^>]*>/gi, RE_IMG_TAG_HINT = /<\s*img\b/i, RE_AUDIO_TAG_HINT = /<(?:audio|source)\b/i;
  const RE_SENT_PUNCT = /[.!?。！？]/, RE_SENT_TRAIL = /[\x22\x27”’)\]]/, RE_EDGE_PUNCT = /^[,;:–—-]$/;
  const RE_SNAP_END_SEP = /[\s,;:–—\-!?]/, RE_SNAP_START_SEP = /[\s,;:–—\-.!?]/;
  const RE_ABBREV_MULTI = /(?:^|[\s(\[\x22\x27“‘,/;-])(?:[A-Za-z]{1,2}\.){2,}$/;
  const RE_ABBREV_SINGLE = /(?:^|[\s(\[\x22\x27“‘,/;-])([A-Za-z]{1,8})\.$/, RE_ESCAPED_REGEX = /[.*+?^${}()|[\]\\]/g;
  const RE_TITLE_STRIPS = [
    /「新东方.*$/i, /\s*[-–|_]\s*(?:新东方|koolearn).*$/i, /答案及解析.*$/i,
    /[_|–-]\s*(?:雅思|托福)(?:阅读|听力|写作|口语)?(?:练习|真题|模考|解析|机考|范文|备考).*$/i,
  ];
  const innerClassRegexCache = new Map();

  const doc = () => (typeof document !== "undefined" && document ? document : null);
  const isObj = (v) => v !== null && typeof v === "object", isPlainObj = (v) => isObj(v) && !Array.isArray(v);
  const asArr = (v) => (Array.isArray(v) ? v : []), lower = (v) => String(v || "").toLowerCase(), strVal = (v) => (typeof v === "string" ? v : "");
  const isEl = (n) => Boolean(n && n.nodeType === 1), isConnectedEl = (n) => isEl(n) && n.isConnected !== false;
  const upperTag = (el) => String(el?.tagName || "").toUpperCase();
  const MAX_RECENT_BRIDGE_ERRORS = 5, GLOBAL_ERROR_WINDOW_MS = 5000, GLOBAL_ERROR_MAX_PER_WINDOW = 3;
  const ERROR_REDACTION_RULES = [
    [/(^|[\s\x22\x27{(])((?:set-)?cookie\s*:\s*)[^\x22\x27\r\n}]+/gi, "$1$2[redacted]"],
    [/\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{6,}/gi, "$1 [redacted]"],
    [/((?:^|[\s&,;?\x22\x27{(])(?:cookie|set-cookie|authorization|proxy-authorization|access_?token|refresh_?token|id_?token|auth_?token|token|ticket|secret|password|passwd|pwd|session(?:id)?|sid|jsessionid|sign(?:ature)?|api_?key|app_?key|xdf_?sid|koo_?token|phone|mobile|tel|email|user(?:name|id)?|account)[\x22\x27]?\s*[:=]\s*)(?:\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\s&,;}\x22\x27)]+)/gi, "$1[redacted]"],
    [/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g, "[redacted]"],
    [/(^|[^\d])1[3-9]\d{9}(?=[^\d]|$)/g, "$1[redacted]"],
  ];
  const BRIDGE_ERROR_FILE_RE = /KoolearnCaptureBridge|ieltsWorkbench|ielts_wb/i;
  const BRIDGE_ERROR_SYM_RE = /(?:KoolearnCaptureBridge|__ieltsWorkbench|__ieltsWb|ieltsWorkbench(?:AutoCapture|LoginState|Selection|QuickSaveSelection|QuickHighlight|MediaDiscovered|PracticeActivity)|wrappedFetch|wrappedOpen|wrappedSend|wrappedHistoryState|wrappedMediaPlay|dispatchSharedMutations|attemptAutoCapture|postAutoCaptureMessage|emitAutoCaptureFailed|handleRouteChange|syncRouteFromHost|detectLoginState|checkAndReportLoginState|pushCacheEntry|enforceCacheHeapBudget|pruneMemoryCaches|recordActivity|enqueueActivityEvent|flushActivityQueue|shadowTap|onActivity)/i;

  const sanitizeErrorText = (raw, maxLen = 160) => {
    let out = String(raw || "").replace(RE_WS, " ").trim();
    if (!out) return "";
    for (const [re, rep] of ERROR_REDACTION_RULES) out = out.replace(re, rep);
    return out.slice(0, maxLen);
  };
  const recentBridgeErrors = [];
  const bridgeDiagnostics = { js_errors: 0, trimmed_excerpt: 0, evicted_result_api: 0, total_js_errors: 0, total_trimmed_excerpt: 0, total_evicted_result_api: 0 };
  const bumpDiag = (k) => { bridgeDiagnostics[k] += 1; bridgeDiagnostics[`total_${k}`] += 1; };
  const resetRouteBridgeDiagnostics = () => {
    bridgeDiagnostics.js_errors = bridgeDiagnostics.trimmed_excerpt = bridgeDiagnostics.evicted_result_api = 0;
    recentBridgeErrors.length = 0;
  };
  const recordTrimmedExcerpt = () => bumpDiag("trimmed_excerpt");
  const recordEvictedResultApi = () => bumpDiag("evicted_result_api");
  const extractErrorInfo = (stage, err) => {
    const cleanStage = String(stage || "unknown").replace(RE_WS, "_").slice(0, 48) || "unknown";
    let name = "Error", rawMsg = "";
    try {
      if (isObj(err)) {
        if (typeof err.name === "string" && err.name.trim()) name = err.name.trim().slice(0, 48);
        rawMsg = typeof err.message === "string" ? err.message : typeof err.reason === "string" ? err.reason : String(err);
      } else if (err != null) rawMsg = String(err);
    } catch (_) { rawMsg = "unserializable_error"; }
    return { stage: cleanStage, name, msg: sanitizeErrorText(rawMsg, 160) };
  };
  const recordBridgeError = (stage, err) => {
    bumpDiag("js_errors");
    const errFirst = err === undefined && (stage instanceof Error || (isObj(stage) && ("message" in stage || "stack" in stage)));
    recentBridgeErrors.push(extractErrorInfo(errFirst ? "unknown" : stage, errFirst ? stage : err));
    if (recentBridgeErrors.length > MAX_RECENT_BRIDGE_ERRORS) recentBridgeErrors.splice(0, recentBridgeErrors.length - MAX_RECENT_BRIDGE_ERRORS);
  };
  const snapshotRecentErrors = () => recentBridgeErrors.map(({ stage, name, msg }) => ({ stage, name, msg }));
  const snapshotBridgeDiagnostics = () => ({ ...bridgeDiagnostics });
  const tryRun = (fn, fallback, stage) => { try { return fn(); } catch (err) { if (stage) recordBridgeError(stage, err); return fallback; } };
  const safeRun = (fn, stage) => { try { fn(); } catch (err) { recordBridgeError(stage || "safe_run", err); } };
  const safeHref = () => tryRun(() => String(window.location?.href || ""), "") || tryRun(() => String(doc()?.URL || ""), "");
  let cachedResolveRaw = "";
  let cachedResolveBase = "";
  let cachedResolveResult = null;
  const resolveUrl = (rawUrl) => {
    if (!rawUrl) return null;
    const raw = String(rawUrl);
    const base = safeHref() || "https://ielts.koolearn.com/";
    if (raw === cachedResolveRaw && base === cachedResolveBase) return cachedResolveResult;
    const parsed = tryRun(() => new URL(raw, base), null);
    cachedResolveRaw = raw;
    cachedResolveBase = base;
    cachedResolveResult = parsed;
    return parsed;
  };
  const initialParsedOrigin = resolveUrl(safeHref());
  const initialOriginProtocol = lower(initialParsedOrigin?.protocol);
  const initialOriginHost = lower(initialParsedOrigin?.hostname).replace(/\.+$/, "");
  const isHttpInitialOrigin = initialOriginProtocol === "https:" || initialOriginProtocol === "http:";
  const isKoolearnOrigin = isHttpInitialOrigin && KOOLEARN_HOSTS.has(initialOriginHost);
  const isAuthSignalOrigin = isHttpInitialOrigin && AUTH_SIGNAL_HOSTS.has(initialOriginHost);
  const entryRid = (e) => normalizeEntityToken(e?.__resultId || e?.result_id || "");
  const entryPKey = (e) => lower(e?.__passageKey || e?.passage_key);
  const firstToken = (keys, ...objs) => {
    for (const o of objs) {
      const t = o ? tokenFromObj(o, keys) : "";
      if (t) return t;
    }
    return "";
  };
  const unwrapDataObj = (v) => (isPlainObj(v?.data) ? v.data : isObj(v) ? v : null);
  const getElSrc = (el) => el?.getAttribute?.("src") || strVal(el?.src);
  const recordingUrlOf = (o) => normalizeMediaUrl(o?.recordingUrl || o?.recording_url || "");
  const normPathOf = (rawUrl) => {
    const p = resolveUrl(rawUrl || safeHref());
    return p ? normalizeRoutePathname(p.pathname) : "";
  };
  const qParamOf = (urlOrParsed, names) => {
    const p = typeof urlOrParsed === "string" ? resolveUrl(urlOrParsed) : urlOrParsed;
    if (!p?.searchParams) return "";
    return tryRun(() => {
      for (const name of names) {
        const v = p.searchParams.get(name);
        if (v && String(v).trim()) return String(v).trim();
      }
      const lowerNames = new Set(names.map((n) => n.toLowerCase()));
      let found = "";
      p.searchParams.forEach((val, key) => {
        if (!found && lowerNames.has(lower(key)) && String(val).trim()) found = String(val).trim();
      });
      return found;
    }, "");
  };
  const walkAncestors = (start, maxDepth, fn) => {
    for (let cur = start, d = 0; cur && d < maxDepth; d += 1, cur = cur.parentElement || cur.parentNode || null) {
      if (fn(cur, d)) return true;
    }
    return false;
  };
  const HIDDEN_TAG_NAMES = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE"]);
  const hasHiddenDomAttr = (el, includeClutter) =>
    typeof el?.getAttribute === "function" && (
      (includeClutter && el.getAttribute("data-ielts-wb-clutter") === "1") ||
      el.getAttribute("hidden") !== null ||
      lower(el.getAttribute("aria-hidden")) === "true"
    );
  const hasHiddenInlineStyle = (el, checkAttr, checkOpacity) => {
    if (checkAttr && typeof el?.getAttribute === "function") {
      const attr = lower(el.getAttribute("style"));
      if (attr && (RE_INLINE_STYLE_HIDDEN.test(attr) || (checkOpacity && RE_INLINE_STYLE_OPACITY_ZERO.test(attr)))) return true;
    }
    return Boolean(el?.style && (lower(el.style.display) === "none" || lower(el.style.visibility) === "hidden"));
  };
  const safeComputedStyle = (el, requireReal) =>
    el && (!requireReal || (isEl(el) && isRealDomElement(el))) &&
    typeof window !== "undefined" && typeof window.getComputedStyle === "function"
      ? tryRun(() => window.getComputedStyle(el), null) : null;
  const indexOfExactOrCI = (hay, needle) => {
    const idx = hay.indexOf(needle);
    return idx >= 0 ? idx : lower(hay).indexOf(lower(needle));
  };
  function makeUniqueCollector(cap) {
    const items = [];
    const seen = new Set();
    return {
      items,
      add(key, stored) {
        if (key && !seen.has(key) && (!cap || items.length < cap)) {
          seen.add(key);
          items.push(stored !== undefined ? stored : key);
        }
      },
    };
  }
  const isObjectiveResultUrl = (u) => u.includes("gettestresultinfobyresultid") || u.includes("getmockreport");
  const isWritingReadUrl = (u, includeLast) =>
    u.includes("getusernotelist") || u.includes("mywriteanswer") || u.includes("writing/report") ||
    (includeLast && u.includes("getlastusernote"));
  const isWritingSubmitEntry = (entry, lowerUrl) =>
    (lowerUrl || lower(entry?.url)).includes("saveusernote") &&
    isFormalWritingSubmit(resolveUrl(entry.url), entry.request_body, entry.body);
  const isWritingApiUrl = (u) => isWritingReadUrl(u, true) || u.includes("saveusernote");
  const isSpeakApiUrl = (u) => u.includes("submitoralanswer") || u.includes("recordingwall/") || u.includes("orderquestionlist");
  const isSpeakingResultApiUrl = (u) => /submitoralanswer|recordingwall\/(?:getanswerbyresultid|studentlist)/.test(u);
  const isQuestionEndpointUrl = (u, includeNextData) =>
    u.includes("getquestiondata") || u.includes("getquestionbycode") || u.includes("getquestioninfosby") ||
    (includeNextData && u.includes("/_next/data/"));
  const isResultApiEntry = (entry) => {
    if (!entry) return false;
    const eu = lower(entry.url);
    return Boolean(eu && (
      isObjectiveResultUrl(eu) || isWritingReadUrl(eu, false) || isSpeakingResultApiUrl(eu) || isWritingSubmitEntry(entry, eu)
    ));
  };
  const countEvictedResultEntry = (entry, seen) => {
    if (!entry || !isResultApiEntry(entry)) return;
    if (seen) {
      if (seen.has(entry)) return;
      seen.add(entry);
    }
    recordEvictedResultApi();
  };
  const countEvictedBucketResults = (bucket, seen) => {
    bucket?.forEach((entry) => countEvictedResultEntry(entry, seen));
  };
  const isNumStatus = (v, n) => v === n || v === String(n);

  const timers = Object.create(null);
  const hasTimer = (k) => timers[k] != null;
  function clearTimer(k) {
    if (timers[k] == null) return;
    tryRun(() => clearTimeout(timers[k]));
    timers[k] = null;
  }
  const clearTimers = (...keys) => keys.forEach(clearTimer);
  function setTimer(k, ms, fn) {
    clearTimer(k);
    timers[k] = setTimeout(() => {
      timers[k] = null;
      fn();
    }, ms);
  }

  function evictLruExcept(coll, maxSize, keepPred, onEvict) {
    while (coll.size > maxSize) {
      let delKey;
      if (keepPred) { for (const k of coll.keys()) if (!keepPred(k)) { delKey = k; break; } }
      if (delKey === undefined) delKey = coll.keys().next().value;
      if (delKey === undefined) break;
      const delVal = typeof coll.get === "function" ? coll.get(delKey) : delKey;
      coll.delete(delKey);
      onEvict?.(delVal, delKey);
    }
  }
  const capCollectionSize = (coll, maxSize) => evictLruExcept(coll, maxSize, null);
  function touchLru(map, key, val, maxSize) { map.delete(key); map.set(key, val); if (maxSize) capCollectionSize(map, maxSize); }
  const safePerfNow = () => tryRun(() => { const v = typeof performance !== "undefined" ? performance?.now?.() : 0; return Number.isFinite(v) ? v : 0; }, 0);
  const roundMs = (raw) => { const v = Number(raw); return Number.isFinite(v) && v > 0 ? Math.round(v * 100) / 100 : 0; };
  let attemptGroupCounter = 0, globalErrorWindowStart = 0, globalErrorWindowCount = 0, lastGlobalErrorSig = "";
  const nextAttemptGroupId = () => `ag_${tryRun(() => Date.now(), 0).toString(36)}_${(attemptGroupCounter += 1)}_${Math.floor(Math.random() * 0x1000000).toString(36).padStart(5, "0")}`;
  const isBridgeRelatedGlobalError = (filename, message, stack) =>
    BRIDGE_ERROR_FILE_RE.test(String(filename || "")) || BRIDGE_ERROR_SYM_RE.test(`${String(message || "")}\n${String(stack || "")}`);
  const sampleGlobalError = (stage, errLike, filename, fallbackMsg) => tryRun(() => {
    const msg = strVal(errLike?.message) || strVal(fallbackMsg) || (errLike != null ? String(errLike) : "");
    if (!isBridgeRelatedGlobalError(filename, msg, strVal(errLike?.stack))) return;
    const now = tryRun(() => Date.now(), 0);
    if (!globalErrorWindowStart || now - globalErrorWindowStart >= GLOBAL_ERROR_WINDOW_MS) {
      globalErrorWindowStart = now; globalErrorWindowCount = 0; lastGlobalErrorSig = "";
    }
    if (globalErrorWindowCount >= GLOBAL_ERROR_MAX_PER_WINDOW) return;
    const sig = `${stage}:${strVal(errLike?.name) || "Error"}:${msg.slice(0, 80)}`;
    if (sig === lastGlobalErrorSig && globalErrorWindowCount > 0) return;
    globalErrorWindowCount += 1; lastGlobalErrorSig = sig;
    recordBridgeError(stage, errLike || msg);
  });

  const networkCache = [], pinnedCacheByPassage = new Map(), observedMediaByPassage = new Map();
  const reportedMediaUrls = new Set(), stickyMetaByKey = new Map();
  let nextSequence = 0, passageEnteredSeq = 0, passageEnteredPerfTime = 0, lastPassageKey = null, lastObservedHref = "";

  const freshRoute = (enteredSeq = 0, triggerSource = "unknown") => ({
    enteredSeq, enteredPerfMs: safePerfNow(), attemptGroupId: nextAttemptGroupId(),
    ready: false, writingSubmit: false, speakingSubmit: false, accepted: false, dispatchedFp: "", triggerSource,
  });
  let route = freshRoute(), resultDomObserverPendingReadyHandler = null, isAttemptingAutoCapture = false;
  const activeObs = { resultDom: false, loginHydration: false, loginPortal: false, hlRestore: false };
  const pendingVis = { resultDom: false, loginDom: false, loginStop: false, hlRestore: false };
  const pendingResultMutationNodes = new Set(), autoCaptureFailureEmittedKeys = new Set();
  const dispatchedTierByFp = new Map(), acceptedFingerprints = new Set(), lastDispatchedCoverageByFp = new Map();
  const lastPostedSnapshotHashByFp = new Map(), incompleteRetryCountByFp = new Map(), lastSpeakingMyRecordSigByRoute = new Map();
  const dispatchedTierByAlias = new Map(), acceptedAliases = new Set(), lastDispatchedCoverageByAlias = new Map();
  const AUTO_CAPTURE_FAILURE_REASONS = new Set(["dom_observer_timeout", "readiness_timeout", "incomplete_exhausted", "bridge_exception"]);
  const FP_RESET_MAPS = [dispatchedTierByFp, acceptedFingerprints, lastDispatchedCoverageByFp, lastPostedSnapshotHashByFp, incompleteRetryCountByFp];
  const ALIAS_RESET_MAPS = [dispatchedTierByAlias, acceptedAliases, lastDispatchedCoverageByAlias];
  const stopFlaggedSub = (key, id, unsub = unsubscribeBodySubtree) => { if (activeObs[key]) { activeObs[key] = false; unsub(id); } };
  const startFlaggedSub = (key, id, cb, sub = subscribeBodySubtree, unsub = unsubscribeBodySubtree) => {
    activeObs[key] = true;
    if (sub(id, cb)) return true;
    stopFlaggedSub(key, id, unsub);
    return false;
  };
  const deferOnHidden = (visKey, onDefer) => {
    if (!isDocumentHidden()) return false;
    pendingVis[visKey] = true; onDefer?.(); return true;
  };
  const restoreMapEntry = (map, k, val) => (val !== undefined ? map.set(k, val) : map.delete(k));
  const touchDispatchedTierCov = (fp, alias, tier, cov) => {
    touchLru(dispatchedTierByFp, fp, tier, 128); touchLru(lastDispatchedCoverageByFp, fp, cov, 128);
    if (alias) { touchLru(dispatchedTierByAlias, alias, tier, 128); touchLru(lastDispatchedCoverageByAlias, alias, cov, 128); }
  };
  const clearDispatchedTierCov = (fp, alias, includeHash = false) => {
    dispatchedTierByFp.delete(fp); lastDispatchedCoverageByFp.delete(fp);
    if (includeHash) lastPostedSnapshotHashByFp.delete(fp);
    if (alias) { dispatchedTierByAlias.delete(alias); lastDispatchedCoverageByAlias.delete(alias); }
  };
  const makeBaseTelemetry = (trigger, extra) => ({
    attempt_group_id: route.attemptGroupId,
    trigger_source: String(trigger || route.triggerSource || "unknown"),
    route_to_dispatch_ms: roundMs(safePerfNow() - route.enteredPerfMs),
    recent_errors: snapshotRecentErrors(),
    diagnostics: snapshotBridgeDiagnostics(),
    ...extra,
  });

  let lastSelectionWasActive = false, lastSelectionPayloadHash = "", activeHighlightRanges = [], activeHighlightIntervalsCache = null;
  let lastContextHighlightId = "", lastActiveSelectionSnapshot = null, isPointerSelecting = false, highlightRestoreAttemptCount = 0;
  let isApplyingInternalAnonWrap = false;
  const HIGHLIGHT_STORAGE_PREFIX = "ielts_wb_hl_v1:", HIGHLIGHT_STYLE_ID = "ielts-wb-hl-style", HIGHLIGHT_NAME = "ielts-wb-hl";
  const HIGHLIGHT_ANON_WRAPPER_TAG = "ielts-wb-hl-text", HIGHLIGHT_ANON_WRAPPER_TAG_UPPER = "IELTS-WB-HL-TEXT", HIGHLIGHT_ANON_ATTR = "data-ielts-wb-anon";
  const MAX_PAGE_HIGHLIGHTS = 120, MAX_HIGHLIGHT_SELECTION_CHARS = 4000, HIGHLIGHT_CONTEXT_WINDOW_CHARS = 40, MAX_IN_MEMORY_HIGHLIGHT_KEYS = 24;
  const inMemoryHighlightsByKey = new Map(), storageWriteFailedKeys = new Set();

  const LOGIN_POSITIVE_SELECTOR = clsSel([
    "style_personal-center__", "personal-center__", "style_personal-info__", "personal-info__",
    "style_user-panel-login__", "user-panel-login__", "style_practice-list-login__", "practice-list-login__",
    "style_user-header-name__", "user-header-name__", "UserInfo_isLogin__", "UserInfo_user-name__",
  ]);
  const LOGIN_LOADING_SELECTOR =
    '[class*="login-box__"] [class*="placeholder__"], [class*="style_header-wrap__"] [class*="style_placeholder__"]';
  const LOGIN_HEADER_EXPLICIT_LOGOUT_SELECTOR = clsSel([
    "style_button-ieltsLogin__", "button-ieltsLogin__", "style_button-Login__", "button-Login__",
  ]);
  const LOGIN_HEADER_GENERIC_LOGOUT_SELECTOR =
    '[class*="login-box__"] [class*="style_btn__"], [class*="login-box__"] button, [class*="login-box__"] a';
  const LOGIN_SIDEBAR_LOGOUT_SELECTOR = '.user-login-btn, [class*="UserInfo_login__"], [class*="style_no-login-warp__"]';
  const LOGIN_CONTAINER_SELECTOR = `${clsSel([
    "style_header-wrap__", "style_home-wrapper-right__", "List_sider__", "login-box__", "user-panel__", "UserInfo_wrapper__",
  ])}, .dxlogin-root`;
  const PURIFIER_HIDDEN_CONTAINER_RE = /(?:style_header-wrap__|style_head-warp__|style_home-wrapper-right__|List_sider__)/;
  const SITE_HIDE_CLASS_RE = /(?:^|\s)(?:hidden|hide|is-hidden|d-none|ant-hidden)(?:\s|$)/i;
  const AUTH_MUTATION_CLASS_RE = /(?:login|personal|user|avatar|avator|header|placeholder|dxlogin|logout)/i;
  const LOGIN_TEXT_RE = /^(?:立即)?登录(?:\/注册)?$/;
  const NOT_LOGIN_MESSAGE_RE = /(?:not\s*login|unlogin|no\s*login|未登录|请先?登录|登录(?:已)?过期|登录(?:已)?失效)/i;
  const IGNORED_LOGIN_MUTATION_TAGS = new Set(["SCRIPT", "STYLE", "LINK", "META", "NOSCRIPT", "BR", "HR", "AUDIO", "VIDEO", "SOURCE"]);
  const IGNORED_LOGIN_LEAF_CLASS_RE = /(?:^|[\s_-])(?:time|timer|clock|countdown|progress|duration|sec|minute|audio|lyric)(?:$|[\s_-]|__)/i;

  const freshLoginRoute = () => ({ domPositive: false, everDomPositive: false, domPositiveSeq: 0, dxPortalOpen: false });
  let loginRoute = freshLoginRoute();
  let authSignalSeq = 0;
  let authApiState = null;
  let lastPostedLoginValue = null;
  let lastPostedLoginWasFinalFalse = false;
  let lastPostedLoginRouteKey = "";
  let loginObserverStartedAt = 0;
  let loginObserverCapMs = LOGIN_OBSERVER_HYDRATION_CAP_MS;

  let sharedMutationObserver = null;
  let sharedDomObserverPendingReady = false;
  const bodySubtreeSubscribers = new Map();
  const bodyPortalSubscribers = new Map();
  const containerObserverEntries = new Map();
  const sharedObservedTargets = new Map();

  const notifyMutationCallbacks = (callbacks, recs) => {
    if (recs?.length) for (const cb of callbacks) safeRun(() => cb(recs), "dom_observer_cb");
  };
  const isChildListRec = (r) => Boolean(r && (!r.type || r.type === "childList"));

  function mergeObserverOptions(prev, next) {
    if (!prev) return next;
    const childList = Boolean(prev.childList || next.childList);
    const characterData = Boolean(prev.characterData || next.characterData);
    const attributes = Boolean(prev.attributes || next.attributes);
    const subtree = Boolean(prev.subtree || next.subtree);
    const merged = {};
    if (childList) merged.childList = true;
    if (characterData) merged.characterData = true;
    if (subtree) merged.subtree = true;
    if (attributes) {
      merged.attributes = true;
      if (prev.attributeOldValue || next.attributeOldValue) merged.attributeOldValue = true;
      const prevUnfiltered = Boolean(prev.attributes && !Array.isArray(prev.attributeFilter));
      const nextUnfiltered = Boolean(next.attributes && !Array.isArray(next.attributeFilter));
      if (!prevUnfiltered && !nextUnfiltered) {
        const union = new Set([
          ...(prev.attributes && Array.isArray(prev.attributeFilter) ? prev.attributeFilter : []),
          ...(next.attributes && Array.isArray(next.attributeFilter) ? next.attributeFilter : []),
        ]);
        if (union.size) merged.attributeFilter = Array.from(union).sort();
      }
    }
    return merged;
  }

  function observerOptionSignature(o) {
    return [
      o?.childList ? 1 : 0,
      o?.characterData ? 1 : 0,
      o?.attributes ? 1 : 0,
      o?.subtree ? 1 : 0,
      o?.attributes && o?.attributeOldValue ? 1 : 0,
      o?.attributes ? (Array.isArray(o.attributeFilter) ? o.attributeFilter.slice().sort().join(",") : "*") : "-",
    ].join("|");
  }

  function dispatchSharedMutations(records) {
    if (!Array.isArray(records) || !records.length) return;
    const body = doc()?.body;
    if (bodyPortalSubscribers.size && body) {
      notifyMutationCallbacks(bodyPortalSubscribers.values(), records.filter((r) => isChildListRec(r) && r.target === body));
    }
    if (containerObserverEntries.size) {
      for (const spec of Array.from(containerObserverEntries.values())) {
        if (!spec?.elements?.size) continue;
        const attrFilter = Array.isArray(spec.options?.attributeFilter) ? spec.options.attributeFilter : null;
        const matched = records.filter((r) => r && !(r.type === "attributes" && !spec.options.attributes) &&
          !(r.type === "attributes" && attrFilter && r.attributeName && !attrFilter.includes(r.attributeName)) &&
          !(r.type === "childList" && !spec.options.childList) &&
          !(r.type === "characterData" && !spec.options.characterData) &&
          walkAncestors(r.target, 64, (cur) => spec.elements.has(cur)));
        if (matched.length) notifyMutationCallbacks([spec.callback], matched);
      }
    }
    if (bodySubtreeSubscribers.size) notifyMutationCallbacks(bodySubtreeSubscribers.values(), records.filter(isChildListRec));
  }

  function syncSharedMutationObserver() {
    const d = doc();
    if (typeof MutationObserver !== "function" || !d) return false;
    const body = d.body, needsSub = bodySubtreeSubscribers.size > 0, needsPortal = bodyPortalSubscribers.size > 0;
    let activeContainers = 0;
    containerObserverEntries.forEach((spec) => {
      if (!spec?.elements) return;
      for (const el of Array.from(spec.elements)) if (!el || el.isConnected === false) spec.elements.delete(el);
      activeContainers += spec.elements.size;
    });
    if (!needsSub && !needsPortal && !activeContainers) {
      if (sharedMutationObserver && sharedObservedTargets.size) tryRun(() => sharedMutationObserver.disconnect());
      sharedObservedTargets.clear();
      return false;
    }
    if (!body && !activeContainers) {
      if (!sharedDomObserverPendingReady && typeof d.addEventListener === "function") {
        sharedDomObserverPendingReady = true;
        d.addEventListener("DOMContentLoaded", () => { sharedDomObserverPendingReady = false; syncSharedMutationObserver(); }, { once: true });
      }
      return sharedDomObserverPendingReady;
    }
    const desiredTargets = new Map();
    const addDesired = (target, opts) => {
      if (!target || !opts) return;
      desiredTargets.set(target, mergeObserverOptions(desiredTargets.get(target), opts));
    };
    if (body && (needsSub || needsPortal)) addDesired(body, { childList: true, subtree: needsSub });
    containerObserverEntries.forEach((spec) => spec?.elements?.forEach((el) => addDesired(el, spec.options)));
    if (!desiredTargets.size) {
      if (sharedMutationObserver && sharedObservedTargets.size) tryRun(() => sharedMutationObserver.disconnect());
      sharedObservedTargets.clear();
      return false;
    }
    const desiredEntries = new Map();
    desiredTargets.forEach((opts, target) => desiredEntries.set(target, { options: opts, sig: observerOptionSignature(opts) }));
    let needsReset = false;
    for (const [el, prevSig] of sharedObservedTargets.entries()) {
      const next = desiredEntries.get(el);
      if (!next || next.sig !== prevSig) { needsReset = true; break; }
    }
    if (!sharedMutationObserver) {
      if (!(sharedMutationObserver = tryRun(() => new MutationObserver(dispatchSharedMutations), null, "dom_observer_create"))) {
        sharedObservedTargets.clear();
        return false;
      }
      sharedObservedTargets.clear();
      needsReset = false;
    } else if (needsReset) {
      tryRun(() => sharedMutationObserver.disconnect());
      sharedObservedTargets.clear();
    }
    let observedAny = sharedObservedTargets.size > 0;
    const obs = (target, entry) => tryRun(() => {
      sharedMutationObserver.observe(target, entry.options);
      sharedObservedTargets.set(target, entry.sig);
      observedAny = true;
    }, undefined, "dom_observer_observe");
    desiredEntries.forEach((entry, target) => {
      if (!sharedObservedTargets.has(target)) obs(target, entry);
    });
    if (!observedAny) {
      tryRun(() => sharedMutationObserver.disconnect());
      sharedObservedTargets.clear();
    }
    return observedAny;
  }

  function subscribeObserver(map, id, cb) {
    if (!id || typeof cb !== "function") return false;
    map.set(String(id), cb);
    return syncSharedMutationObserver();
  }
  const unsubscribeObserver = (map, id) => { if (id && map.delete(String(id))) syncSharedMutationObserver(); };
  const subscribeBodySubtree = (id, cb) => subscribeObserver(bodySubtreeSubscribers, id, cb);
  const unsubscribeBodySubtree = (id) => unsubscribeObserver(bodySubtreeSubscribers, id);

  if (isKoolearnOrigin) {
    window.__ieltsWorkbenchDomObserver = {
      subscribeBodySubtree, unsubscribeBodySubtree,
      getStats() {
        let containerTargets = 0;
        containerObserverEntries.forEach((s) => { containerTargets += s?.elements?.size || 0; });
        return {
          bodySubtreeSubscribers: bodySubtreeSubscribers.size,
          bodySubtreeSubscriberIds: Array.from(bodySubtreeSubscribers.keys()),
          bodyPortalSubscribers: bodyPortalSubscribers.size,
          containerTargets,
        };
      },
    };
    for (const item of asArr(window.__ieltsWbPendingDomSubscribers).splice(0)) {
      if (item?.id && typeof item.callback === "function") subscribeBodySubtree(item.id, item.callback);
    }
  }

  lastObservedHref = safeHref();
  const canonicalPracticeHost = (host) => {
    const h = lower(host).trim();
    return h === "ielts.koolearn.com" ? "liuxue.koolearn.com" : h;
  };
  function canonicalRouteUrl(rawUrl, opts) {
    const p = resolveUrl(rawUrl);
    if (!p) return String(rawUrl || "").trim().toLowerCase();
    const host = canonicalPracticeHost(p.hostname);
    const port = p.port && !((p.protocol === "https:" && p.port === "443") || (p.protocol === "http:" && p.port === "80")) ? `:${p.port}` : "";
    let path = normalizeRoutePathname(p.pathname).replace(/\/{2,}/g, "/");
    if (path.length > 1) path = path.replace(RE_TRAILING_SLASH, "");
    const isApiPath = path.includes("/chuguoapi/") || path.includes("/api/");
    const stripSet = isApiPath ? TRACKING_QUERY_PARAMS : VOLATILE_QUERY_PARAMS;
    const stripSpeakResultParams = !isApiPath && (Boolean(opts?.stripSpeakingResultParams) || isSpeakingPath(path));
    const pairs = [];
    tryRun(() => {
      p.searchParams.forEach((val, key) => {
        const lk = lower(key).trim();
        if (!lk || lk.startsWith("utm_") || stripSet.has(lk) || (stripSpeakResultParams && SPEAKING_VIEW_QUERY_PARAMS.has(lk))) return;
        pairs.push([lk, String(val || "").trim()]);
      });
    });
    pairs.sort((a, b) => (a[0] !== b[0] ? (a[0] < b[0] ? -1 : 1) : (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0)));
    const qStr = pairs.length ? `?${pairs.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join("&")}` : "";
    return `${lower(p.protocol)}//${host}${port}${path}${qStr}`;
  }
  const canonicalAliasKeyFromFp = (fp) => {
    const raw = String(fp || "").trim();
    if (!raw) return "";
    const parts = raw.split(":");
    if (parts.length < 4) return "";
    const skill = lower(parts[1]).trim();
    const kind = lower(parts[2]).trim();
    const id = normalizeEntityToken(parts[3]);
    if (!skill || !id) return "";
    if (AUTHORITATIVE_FP_KINDS.has(kind)) {
      const qual = parts.slice(4).map(normalizeEntityToken).filter(Boolean).join(":");
      return `${skill}:rec:${id}${qual ? `:${qual}` : ""}`;
    }
    if (skill === "speaking" && (kind === "q" || kind === "part23" || kind === "entity") && !id.startsWith("h")) {
      return `speaking:${kind}:${id}`;
    }
    return "";
  };
  const normalizeAnswerToken = (raw) =>
    cleanText(String(raw || "").replace(/\u3000/g, " ")).toLowerCase().replace(/[‘’]/g, "'").replace(/[“”]/g, '"').replace(/[–—]/g, "-");
  const getEntryMeta = (entry) => {
    if (!isObj(entry)) return null;
    if (entry.__metaResolved) return entry.__meta;
    const meta = isObj(entry.body) ? extractNetworkEntryMetadata(entry.url, entry.body) : null;
    entry.__meta = meta;
    entry.__metaResolved = true;
    return meta;
  };
  const isJsonContentType = (ct) => !ct || lower(ct).includes("json");

  function shouldInspectResponse(rawUrl, status, contentType) {
    const code = Number(status || 0);
    if (code < 200 || code >= 300 || !isJsonContentType(contentType)) return null;
    const parsedUrl = resolveUrl(rawUrl);
    if (!parsedUrl) return null;
    const pageUrl = resolveUrl(safeHref());
    const allowed = Boolean(pageUrl && (
      parsedUrl.origin === pageUrl.origin || (
        parsedUrl.protocol === pageUrl.protocol &&
        KOOLEARN_HOSTS.has(lower(pageUrl.hostname)) && KOOLEARN_HOSTS.has(lower(parsedUrl.hostname))
      )
    ));
    if (!allowed) return null;
    const target = lower(`${parsedUrl.pathname || ""}${parsedUrl.search || ""}`);
    if (IGNORED_PATH_PATTERNS.some((p) => target.includes(p))) return null;
    const relevant = (target.includes("/_next/data/") && target.includes("/ielts/") && !target.includes("/ielts/practice/")) ||
      RELEVANT_ENDPOINT_KEYWORDS.some((kw) => target.includes(kw));
    return relevant ? parsedUrl : null;
  }

  function tryParseJson(rawText, stage) {
    if (typeof rawText !== "string" || !rawText.length || rawText.length > MAX_PAYLOAD_BYTES) return null;
    const trimmed = rawText.trim();
    if (!trimmed || (trimmed[0] !== "{" && trimmed[0] !== "[")) return null;
    return tryRun(() => {
      const parsed = JSON.parse(trimmed);
      return isObj(parsed) ? parsed : null;
    }, null, stage);
  }

  function createMemoizedJsonParser(getRawText) {
    let parsed = false;
    let value = null;
    let parseErr = null;
    let hasErr = false;
    return (stage) => {
      if (!parsed) {
        parsed = true;
        const rawText = getRawText();
        if (typeof rawText === "string" && rawText.length && rawText.length <= MAX_PAYLOAD_BYTES) {
          const trimmed = rawText.trim();
          if (trimmed && (trimmed[0] === "{" || trimmed[0] === "[")) {
            try {
              const obj = JSON.parse(trimmed);
              value = isObj(obj) ? obj : null;
            } catch (err) {
              parseErr = err;
              hasErr = true;
            }
          }
        }
      }
      if (hasErr && stage) recordBridgeError(stage, parseErr);
      return value;
    };
  }

  function parseRequestBody(rawBody) {
    if (rawBody == null) return null;
    const collect = (iter, stringOnly, requireKey) => {
      const out = {};
      let hasKey = false;
      tryRun(() => iter.forEach((val, key) => {
        if (stringOnly && typeof val !== "string") return;
        hasKey = true;
        out[key] = key === "status" && /^\d+$/.test(val) ? parseInt(val, 10) : val;
      }), undefined, "net_parse_req_body");
      return !requireKey || hasKey ? out : null;
    };
    if (typeof rawBody === "string") {
      const parsed = tryParseJson(rawBody);
      return parsed !== null || !rawBody.includes("=")
        ? parsed : tryRun(() => collect(new URLSearchParams(rawBody), false, true), null, "net_parse_req_body");
    }
    const isFD = typeof FormData !== "undefined" && rawBody instanceof FormData;
    if (isFD || (typeof URLSearchParams !== "undefined" && rawBody instanceof URLSearchParams)) return collect(rawBody, isFD);
    const isAB = typeof ArrayBuffer !== "undefined" && (rawBody instanceof ArrayBuffer || Object.prototype.toString.call(rawBody) === "[object ArrayBuffer]");
    const isABView = typeof ArrayBuffer !== "undefined" && typeof ArrayBuffer.isView === "function" && ArrayBuffer.isView(rawBody);
    if (isAB || isABView) {
      const byteLen = rawBody.byteLength;
      if (!byteLen || byteLen > MAX_PAYLOAD_BYTES) return null;
      const decoded = tryRun(() => {
        const bytes = isAB ? new Uint8Array(rawBody) : new Uint8Array(rawBody.buffer, rawBody.byteOffset, rawBody.byteLength);
        return new TextDecoder("utf-8").decode(bytes);
      }, "", "net_decode_req_bytes");
      return decoded ? parseRequestBody(decoded) : null;
    }
    if (typeof rawBody !== "object" || typeof rawBody.getReader === "function" ||
      typeof rawBody.arrayBuffer === "function" || typeof rawBody.byteLength === "number") return null;
    return tryRun(() => (Object.prototype.toString.call(rawBody) === "[object Object]" ? rawBody : null), null);
  }

  const isPrefetchRequest = (input, init) => [init?.headers, isObj(input) ? input.headers : null].some((h) => h && tryRun(() => {
    if (typeof h.get === "function") {
      return lower(h.get("purpose") || h.get("sec-purpose")).includes("prefetch") ||
        Boolean(h.get("x-nextjs-prefetch") || h.get("next-router-prefetch"));
    }
    const pairs = Array.isArray(h) ? h.filter((p) => Array.isArray(p) && p.length >= 2) : typeof h === "object" ? Object.entries(h) : [];
    return pairs.some(([k, v]) => {
      const lk = lower(k);
      return ((lk === "purpose" || lk === "sec-purpose") && lower(v).includes("prefetch")) ||
        lk === "x-nextjs-prefetch" || lk === "next-router-prefetch";
    });
  }, false));

  function isFormalWritingSubmit(parsedUrl, reqBodyParsed, respBody) {
    if (isObj(reqBodyParsed)) {
      if (isNumStatus(reqBodyParsed.status, 1)) return true;
      if (isNumStatus(reqBodyParsed.status, 0)) return false;
    }
    const qStatus = qParamOf(parsedUrl, ["status"]);
    if (qStatus === "1" || qStatus === "0") return qStatus === "1";
    return !reqBodyParsed && isObj(respBody) && isNumStatus(unwrapDataObj(respBody)?.status, 1);
  }

  function extractWritingRecordsFromBody(body) {
    if (!isObj(body)) return [];
    if (Array.isArray(body.data)) return body.data.filter(isObj);
    const data = unwrapDataObj(body) || body;
    const listKeys = ["list", "records", "items", "noteList", "rows", "resultList"];
    const listKey = listKeys.find((k) => Array.isArray(data[k]));
    if (listKey) return data[listKey].filter(isObj);
    if (listKeys.some((k) => Object.prototype.hasOwnProperty.call(data, k) && data[k] == null)) return [];
    if (numericField(data.count) === 0 || numericField(data.total) === 0) return [];
    return [isPlainObj(body.data) ? body.data : body];
  }

  const hasNonEmptyEssayPlainText = (raw) =>
    typeof raw === "string" && Boolean(cleanText(raw.replace(RE_HTML_TAG, " ").replace(/&nbsp;/gi, " ")));

  const extractEssayTextFromWritingRecord = (rec) =>
    isObj(rec) ? rec[ESSAY_TEXT_KEYS.find((k) => hasNonEmptyEssayPlainText(rec[k]))] || "" : "";

  function selectBestWritingRecord(records) {
    let best = null;
    let bestSt = -1;
    let bestRecency = -Infinity;
    for (const rec of asArr(records)) {
      if (!extractEssayTextFromWritingRecord(rec)) continue;
      const st = isNumStatus(rec.status, 1) ? 2 : isNumStatus(rec.status, 0) ? 0 : 1;
      const recency = Number(
        rec.updateTime || rec.update_time || rec.submitTime || rec.createTime || rec.create_time || rec.writingNoteId || rec.id || 0
      ) || 0;
      if (st > bestSt || (st === bestSt && recency >= bestRecency)) {
        best = rec;
        bestSt = st;
        bestRecency = recency;
      }
    }
    return best;
  }

  const writingApiResponseHasEssay = (respBody, reqBodyParsed, requireSubmitted, responseOnly = false) => {
    const okRec = (r) => Boolean(extractEssayTextFromWritingRecord(r) && (!requireSubmitted || !isNumStatus(r.status, 0)));
    if (extractWritingRecordsFromBody(respBody).some(okRec)) return true;
    return !responseOnly && isObj(reqBodyParsed) && okRec(reqBodyParsed);
  };

  const isSpeakingPath = (normPath) => Boolean(normPath) && !isCatalogPathname(normPath) && /^\/ielts\/speak(?:\/|$)/i.test(normPath);
  const isSpeakingRoute = (rawUrl) => isSpeakingPath(normPathOf(rawUrl));
  const isSpeakingQueryParam = (rawUrl, param, expected) => {
    const parsed = resolveUrl(rawUrl || safeHref());
    return Boolean(parsed && isSpeakingRoute(parsed.href) && lower(qParamOf(parsed, [param])) === expected);
  };
  const isSpeakingPart23Route = (rawUrl) => isSpeakingQueryParam(rawUrl, "type", "part23");

  function entryConflictsWithPart23Route(entry, routeKey) {
    if (!entry || !routeKey) return false;
    const reqPKey = lower(entry.__requestPassageKey || entry.request_passage_key).trim();
    if (reqPKey && passageKeysConflict(routeKey, reqPKey)) return true;
    const entryPKeyVal = isSpeakApiUrl(lower(entry.url)) ? entryPKey(entry).trim() : "";
    return Boolean(entryPKeyVal && passageKeysConflict(routeKey, entryPKeyVal));
  }

  function isSpeakingQueryOnlyReplace(prevHref, nextHref) {
    const p = resolveUrl(prevHref);
    const n = resolveUrl(nextHref);
    const pPath = p && n ? normalizeRoutePathname(p.pathname).replace(/\/+$/, "") : "";
    if (!pPath || pPath !== normalizeRoutePathname(n.pathname).replace(/\/+$/, "")) return false;
    if (pPath !== "/ielts/speak/answer" && !/^\/ielts\/speak\/[^/]+\.html$/i.test(pPath)) return false;
    const pId = canonicalPageIdentity(p.href);
    return Boolean(pId && pId === canonicalPageIdentity(n.href) && lower(qParamOf(p, ["type"])) === lower(qParamOf(n, ["type"])));
  }

  function normalizeSpeakingTimeMs(item, fallbackUrl) {
    const rawTime = Number(item?.createTimeNum || item?.createTime || item?.updateTime || 0);
    return Number.isFinite(rawTime) && rawTime > 0 ? (rawTime < 1e12 ? rawTime * 1000 : rawTime)
      : fallbackUrl ? extractTimestampFromRecordingUrl(fallbackUrl) : 0;
  }

  const extractSpeakingChildCodeFromObj = (obj) =>
    isObj(obj) ? SPEAKING_CODE_KEYS.map((k) => (typeof obj[k] === "string" ? cleanText(obj[k]) : "")).find(Boolean) || "" : "";

  function extractSpeakingRecordings(rawUrl, reqBody, respBody, timestamp) {
    const u = lower(rawUrl);
    const kind = u.includes("submitoralanswer") ? "speaking_submit"
      : u.includes("recordingwall/getanswerbyresultid") ? "speaking_result"
      : u.includes("recordingwall/studentlist") ? "speaking_my_record" : null;
    if (!kind) return null;
    if (!isObj(respBody) || (respBody.status != null && !isNumStatus(respBody.status, 0) && String(respBody.status).trim() !== "0")) {
      return { kind, items: [] };
    }
    const mk = (code, url, timeMs, source, priority) => ({ code: lower(code), url, timeMs, source, priority });
    if (kind === "speaking_submit") {
      const url = isObj(reqBody) ? recordingUrlOf(reqBody) : "";
      const tsMs = timestamp ? Date.parse(timestamp) : 0;
      const t = Number.isFinite(tsMs) && tsMs > 0 ? tsMs : extractTimestampFromRecordingUrl(url);
      return { kind, items: url ? [mk(extractSpeakingChildCodeFromObj(reqBody) || "default", url, t, "submit", 3)] : [] };
    }
    if (kind === "speaking_result") {
      return {
        kind,
        items: asArr(respBody.data).flatMap((item, j) => {
          const url = isObj(item) ? recordingUrlOf(item) : "";
          const code = extractSpeakingChildCodeFromObj(item) || `q${j + 1}`;
          return url ? [mk(code, url, normalizeSpeakingTimeMs(item, url), "get_answer", 2)] : [];
        }),
      };
    }
    const best = asArr(respBody.data?.resultList).reduce((acc, item) => {
      const url = isObj(item) ? recordingUrlOf(item) : "";
      const timeMs = url ? normalizeSpeakingTimeMs(item, url) : 0;
      return url && (!acc || timeMs > acc.timeMs) ? { url, timeMs } : acc;
    }, null);
    if (!best) return { kind, items: [] };
    const code = qParamOf(rawUrl, SPEAKING_QUERY_CODE_KEYS) || extractSpeakingChildCodeFromObj(reqBody) || "default";
    return { kind, items: [mk(code, best.url, best.timeMs || extractTimestampFromRecordingUrl(best.url), "student_list", 1)] };
  }
  const isExcludedSpeakingAudioUrl = (rawUrl) => {
    const n = normalizeMediaUrl(rawUrl);
    return !n || lower(n).includes("/yd/imfile/teacher/");
  };
  const hasAncestorMatchingClass = (node, pattern) =>
    walkAncestors(node, 16, (cur) => typeof cur.className === "string" && Boolean(cur.className) && pattern.test(cur.className));

  function isSpeakingAllowedDomAudioNode(node, href) {
    if (!node || hasAncestorMatchingClass(node, RE_SPEAK_MODEL_CLS)) return false;
    if (hasAncestorMatchingClass(node, RE_SPEAK_RECORD_LIST_CLS)) return isSpeakingQueryParam(href, "tab", "my");
    return hasAncestorMatchingClass(node, RE_SPEAK_ALLOWED_CLS);
  }

  const WRITING_PINNED_SLOTS = [
    ["getusernotelist", "writing:note_list"], ["getlastusernote", "writing:last_note"],
    ["mywriteanswer", "writing:my_answer"], ["writing/report", "writing:report"],
  ];

  function extractWritingSlotKey(parsed, reqBodyParsed, body, meta) {
    const taskKeys = ["taskType", "task_type", "task"];
    const qIdKeys = ["questionId", "question_id", "questionCode", "serialNumber", "id"];
    const records = extractWritingRecordsFromBody(body);
    const bestRec = selectBestWritingRecord(records) || records[0] || null;
    const data = unwrapDataObj(body) || body;
    const qInfo = isObj(data?.questionInfo) ? data.questionInfo : isObj(data?.question) ? data.question : data;
    const taskTok =
      normalizeWritingTaskToken(qParamOf(parsed, taskKeys)) ||
      normalizeWritingTaskToken(extractIdFromObject(reqBodyParsed, taskKeys)) ||
      normalizeWritingTaskToken(extractIdFromObject(bestRec, taskKeys)) ||
      normalizeWritingTaskToken(extractIdFromObject(qInfo, taskKeys)) ||
      normalizeWritingTaskToken(
        meta?.serialNumber || extractIdFromObject(bestRec, ["serialNumber", "questionCode"]) || extractIdFromObject(qInfo, ["serialNumber", "questionCode"])
      ) ||
      inferWritingTaskFromText(`${bestRec?.questionName || ""} ${qInfo?.questionName || ""} ${qInfo?.ieltsName || ""} ${meta?.questionName || ""}`);
    const qIdTok =
      normalizeEntityToken(qParamOf(parsed, ["questionId", "question_id", "questionCode", "id"])) ||
      firstToken(["questionId", "question_id", "questionCode", "serialNumber"], reqBodyParsed, bestRec) ||
      normalizeEntityToken(meta?.entityId || meta?.serialNumber || "") ||
      firstToken(qIdKeys, qInfo);
    const validQId = isValidEntity(qIdTok) ? qIdTok : "";
    if (taskTok && validQId) return `${taskTok}:${validQId}`;
    if (validQId) return `q:${validQId}`;
    return taskTok || "";
  }

  function classifyPinnedSlot(rawUrl, reqBodyParsed, body, precomputedMeta) {
    const lUrl = lower(rawUrl);
    const parsed = resolveUrl(rawUrl);
    const rid = () => extractRouteResultId(rawUrl) || tokenFromObj(reqBodyParsed, REQ_RESULT_ID_KEYS) || tokenFromObj(body, RESULT_ID_KEYS);
    const speakCode = (reqFirst) => {
      const a = extractSpeakingChildCodeFromObj(reqBodyParsed);
      const b = qParamOf(parsed, SPEAKING_QUERY_CODE_KEYS);
      return lower((reqFirst ? a || b : b || a) || "latest");
    };
    if (isObjectiveResultUrl(lUrl)) return `${lUrl.includes("getmockreport") ? "mock_report" : "result"}:${rid() || "latest"}`;
    if (lUrl.includes("submitoralanswer")) {
      return extractSpeakingRecordings(rawUrl, reqBodyParsed, body)?.items.length ? `speak:submit:${speakCode(true)}` : null;
    }
    if (lUrl.includes("recordingwall/studentlist")) return `speak:student_list:${speakCode(false)}`;
    if (lUrl.includes("recordingwall/getanswerbyresultid")) {
      const k = ["resultId", "testResultId", "test"];
      return `speak:result:${normalizeEntityToken(qParamOf(parsed, k)) || tokenFromObj(reqBodyParsed, k) || "latest"}`;
    }
    if (lUrl.includes("orderquestionlist")) {
      return `speak:order_list:${normalizeEntityToken(qParamOf(parsed, ["parentLabelId", "labelId", "id"])) || "latest"}`;
    }
    if (isQuestionEndpointUrl(lUrl, false) || lUrl.includes("getieltstreename")) {
      const meta = precomputedMeta !== undefined ? precomputedMeta : extractNetworkEntryMetadata(rawUrl, body);
      if (lUrl.includes("getieltstreename")) return `tree:${lower(meta?.serialNumber || meta?.entityId || meta?.labelId || "latest")}`;
      const fb = parsed ? `${parsed.pathname}${parsed.search}`.slice(-48) : "latest";
      return `question:${lower(meta?.serialNumber || meta?.entityId || meta?.resultId || fb)}`;
    }
    const wSlot = WRITING_PINNED_SLOTS.find(([needle]) => lUrl.includes(needle));
    if (wSlot) {
      const slotMeta = precomputedMeta !== undefined ? precomputedMeta : null;
      const qual = extractWritingSlotKey(parsed, reqBodyParsed, body, slotMeta);
      return qual ? `${wSlot[1]}:${qual}` : wSlot[1];
    }
    if (lUrl.includes("saveusernote")) {
      if (!isFormalWritingSubmit(parsed, reqBodyParsed, body)) return null;
      const slotMeta = precomputedMeta !== undefined ? precomputedMeta : null;
      const qual = extractWritingSlotKey(parsed, reqBodyParsed, body, slotMeta);
      return qual ? `writing:submit:${qual}` : "writing:submit";
    }
    const tk = lUrl.includes("/_next/data/") && body?.pageProps ? extractNextDataTargetKey(rawUrl, body) : "";
    return tk ? `next_data:${tk}` : null;
  }

  function estimateValueBytes(val, depth) {
    if (val == null) return 8;
    if (typeof val === "string") return val.length * 2 + 16;
    if (typeof val !== "object") return 16;
    if (depth >= 4) return 64;
    let sum = 32;
    if (Array.isArray(val)) {
      const lim = Math.min(val.length, 64);
      for (let i = 0; i < lim; i += 1) sum += estimateValueBytes(val[i], depth + 1);
      return val.length > lim ? sum + Math.round((sum / Math.max(1, lim)) * (val.length - lim)) : sum;
    }
    const keys = Object.keys(val);
    const lim = Math.min(keys.length, 48);
    for (let i = 0; i < lim; i += 1) sum += keys[i].length * 2 + estimateValueBytes(val[keys[i]], depth + 1);
    return keys.length > lim ? sum + (keys.length - lim) * 48 : sum;
  }

  const estimateCacheEntryBytes = (entry) => !isObj(entry) ? 0
    : typeof entry.__approxBytes === "number" && entry.__approxBytes > 0 ? entry.__approxBytes
    : (entry.__approxBytes = estimateValueBytes(entry.body, 0) +
      (entry.request_body ? estimateValueBytes(entry.request_body, 0) : 0) + String(entry.url || "").length * 2 + 128);

  function computeTotalCacheApproxBytes() {
    const seen = new Set();
    let total = 0;
    const add = (e) => {
      if (!e || seen.has(e)) return;
      seen.add(e);
      total += estimateCacheEntryBytes(e);
    };
    networkCache.forEach(add);
    pinnedCacheByPassage.forEach((b) => b?.forEach(add));
    return total;
  }

  function enforceCacheHeapBudget(activePassageKey, seenEvicted) {
    const seen = seenEvicted || new Set(), keepKey = activePassageKey || lastPassageKey || canonicalPageIdentity(safeHref()) || "";
    evictLruExcept(pinnedCacheByPassage, MAX_PINNED_PASSAGES, (k) => k === keepKey || k === lastPassageKey, (b) => countEvictedBucketResults(b, seen));
    const overBudget = () => computeTotalCacheApproxBytes() > MAX_CACHE_TOTAL_BYTES;
    if (!overBudget()) return;
    const dropKeys = (map, canDrop, minSize, onDrop) => {
      for (const k of Array.from(map.keys())) {
        if (!overBudget() || map.size <= minSize) break;
        if (canDrop(k)) { const val = map.get(k); map.delete(k); onDrop?.(val, k); }
      }
    };
    dropKeys(pinnedCacheByPassage, (k) => k !== keepKey, 0, (b) => countEvictedBucketResults(b, seen));
    for (let i = 0; i < networkCache.length && overBudget(); ) {
      if (!networkCache[i] || (keepKey && networkCache[i].__passageKey === keepKey)) i += 1;
      else countEvictedResultEntry(networkCache.splice(i, 1)[0], seen);
    }
    while (networkCache.length > 1 && overBudget()) countEvictedResultEntry(networkCache.shift(), seen);
    const activeBucket = keepKey && overBudget() ? pinnedCacheByPassage.get(keepKey) : null;
    if (activeBucket) dropKeys(activeBucket, (s) => !/^(?:result|writing|speak):/.test(s), 1, (e) => countEvictedResultEntry(e, seen));
  }

  const entryMatchesCtxIds = (entry, ctx, includeResultId2) => Boolean(entry && ctx && (
    (ctx.resultId && entry.__resultId === ctx.resultId) ||
    (includeResultId2 && ctx.resultId2 && entry.__resultId === ctx.resultId2) ||
    (ctx.entityId && entry.__entityId === ctx.entityId)
  ));

  function forEachRoutePinnedEntry(ctx, visitor, opts) {
    if (!pinnedCacheByPassage.size || !ctx || ctx.isCatalog) return false;
    const isPart23 = Boolean(opts?.checkPart23 && ctx.isSpeakPart23), incR2 = Boolean(opts?.includeResultId2);
    const scanBucket = (bucket, requireMatch) => {
      for (const entry of bucket ? bucket.values() : []) {
        if (!entry || (isPart23 && ctx.key && entryConflictsWithPart23Route(entry, ctx.key))) continue;
        if ((requireMatch && !entryMatchesCtxIds(entry, ctx, incR2)) || opts?.skipEntry?.(entry)) continue;
        const meta = getEntryMeta(entry);
        if (meta && metaConflictsWithCurrentRoute(meta, ctx)) continue;
        if (visitor(entry, meta) === true) return true;
      }
      return false;
    };
    if (ctx.key && pinnedCacheByPassage.has(ctx.key) && scanBucket(pinnedCacheByPassage.get(ctx.key), false)) return true;
    if (ctx.resultId || (incR2 && ctx.resultId2) || ctx.entityId) {
      for (const [bucketKey, bucket] of pinnedCacheByPassage.entries()) if (bucketKey !== ctx.key && scanBucket(bucket, true)) return true;
    }
    return false;
  }

  function pruneMemoryCaches() {
    const seen = new Set(), activeHref = safeHref(), activeCtx = buildCurrentRouteContext(activeHref);
    const activeKey = activeCtx?.key || canonicalPageIdentity(activeHref) || lastPassageKey || "";
    const belongs = (e) => Boolean(e && ((activeKey && e.__passageKey === activeKey) || (!activeCtx?.isCatalog && entryMatchesCtxIds(e, activeCtx, true))));
    for (const [k, bucket] of Array.from(pinnedCacheByPassage.entries())) {
      if (k === activeKey) continue;
      bucket?.forEach((entry, slotKey) => { if (!belongs(entry)) { bucket.delete(slotKey); countEvictedResultEntry(entry, seen); } });
      if (!bucket?.size) pinnedCacheByPassage.delete(k);
    }
    for (let i = networkCache.length - 1; i >= 0; i -= 1) if (!belongs(networkCache[i])) countEvictedResultEntry(networkCache.splice(i, 1)[0], seen);
    for (const k of Array.from(observedMediaByPassage.keys())) if (k !== activeKey && k !== "__global__") observedMediaByPassage.delete(k);
    if (stickyMetaByKey.size > 8) evictLruExcept(stickyMetaByKey, 8, (k) => k === activeKey || k === lastPassageKey);
    if (lastActiveSelectionSnapshot && lastActiveSelectionSnapshot.storageKey !== getHighlightStorageKey(activeHref)) clearSelectionSnapshot();
    if (innerClassRegexCache.size > 32) innerClassRegexCache.clear();
    enforceCacheHeapBudget(activeKey, seen);
    return getCacheStats();
  }

  function getCacheStats() {
    let pinnedEntryCount = 0;
    pinnedCacheByPassage.forEach((b) => { pinnedEntryCount += b?.size || 0; });
    return {
      ringCount: networkCache.length, pinnedPassageCount: pinnedCacheByPassage.size,
      pinnedEntryCount, totalApproxBytes: computeTotalCacheApproxBytes(),
      maxTotalBytes: MAX_CACHE_TOTAL_BYTES, maxPinnedPassages: MAX_PINNED_PASSAGES,
    };
  }

  function pinEntryForPassage(passageKey, slotKey, entry) {
    if (!passageKey || !slotKey || !entry) return;
    const bucket = pinnedCacheByPassage.get(passageKey) || new Map();
    touchLru(pinnedCacheByPassage, passageKey, bucket);
    bucket.set(slotKey, entry);
    evictLruExcept(bucket, MAX_PINNED_SLOTS_PER_PASSAGE, null, (evicted) => countEvictedResultEntry(evicted));
    enforceCacheHeapBudget(passageKey);
  }

  function pushCacheEntry(url, method, status, body, seq, timestamp, requestBody, requestPassageKey) {
    if (!isObj(body)) return;
    const meta = extractNetworkEntryMetadata(url, body);
    const resolvedResultId = meta?.resultId || extractRouteResultId(url) || tokenFromObj(requestBody, REQ_RESULT_ID_KEYS) || tokenFromObj(body, RESULT_ID_KEYS);
    const resolvedEntityId = meta !== null ? meta.entityId || "" : extractPrimaryRouteId(url) || "";
    const curHref = safeHref(), curRid = extractRouteResultId(curHref);
    const isPreNavDiff = isObjectiveResultUrl(lower(url)) && resolvedResultId && !extractPrimaryRouteId(url) && curRid && curRid !== resolvedResultId;
    const preNavSeg = meta?.skillSeg || extractSkillSegmentFromPath(resolveUrl(curHref)?.pathname || "") || "result";
    const owningPassageKey = meta?.targetKey || (isPreNavDiff ? `${preNavSeg}:result:${resolvedResultId}` : "") || requestPassageKey || canonicalPageIdentity(curHref) || "";
    const entry = {
      __seq: seq, __requestPassageKey: requestPassageKey || "", __passageKey: owningPassageKey,
      __entityId: resolvedEntityId, __resultId: resolvedResultId, __meta: meta, __metaResolved: true,
      url: String(url), method: String(method || "GET").toUpperCase(), status: Number(status || 200),
      timestamp: timestamp || new Date().toISOString(), body, ...(isObj(requestBody) ? { request_body: requestBody } : {}),
    };
    estimateCacheEntryBytes(entry);
    updateStickyMetaFromNetworkEntry(entry.url, body, seq, requestPassageKey, meta);
    const slotKey = classifyPinnedSlot(entry.url, requestBody, body, meta);
    if (slotKey && owningPassageKey) {
      pinEntryForPassage(owningPassageKey, slotKey, entry);
      const currentKey = canonicalPageIdentity(curHref);
      if (currentKey && currentKey !== owningPassageKey && requestPassageKey === currentKey &&
        (isSpeakingPart23Route(curHref) || !meta || !metaConflictsWithCurrentRoute(meta, buildCurrentRouteContext(curHref)))) {
        pinEntryForPassage(currentKey, slotKey, entry);
      }
    }
    let insertAt = networkCache.length;
    while (insertAt > 0 && networkCache[insertAt - 1].__seq > seq) insertAt -= 1;
    networkCache.splice(insertAt, 0, entry);
    while (networkCache.length > MAX_CACHE_ENTRIES) countEvictedResultEntry(networkCache.shift());
    enforceCacheHeapBudget(canonicalPageIdentity(safeHref()) || owningPassageKey);
    discoverAndReportMediaFromNetworkBody(entry.url, body, meta, requestBody, requestPassageKey);
    return entry;
  }

  const clearFpState = (fp) => {
    FP_RESET_MAPS.forEach((c) => c.delete(fp));
    const aliasKey = canonicalAliasKeyFromFp(fp);
    if (aliasKey) ALIAS_RESET_MAPS.forEach((c) => c.delete(aliasKey));
  };
  const tokenFromObj = (obj, keys) => normalizeEntityToken(extractIdFromObject(obj, keys));

  function unwrapQuestionInfo(body) {
    if (!isObj(body)) return null;
    const data = (isObj(body.data) && body.data) || (isObj(body.pageProps) && body.pageProps) || body;
    return (isObj(data.questionInfo) && data.questionInfo) || (isObj(data.question) && data.question) || data;
  }

  const stemOf = (obj) => isObj(obj) ? strVal(obj.stem) || strVal(obj.question?.stem) : "";
  const combinePayloadEntries = (p) => asArr(p?.pinned_cache).concat(asArr(p?.network_cache));
  const payloadRouteKeyOf = (p) => lower(p?.route_context?.passage_key || canonicalPageIdentity(String(p?.source_url || "")));

  function entryConflictsForPayload(e, routeKey, isMockMulti, isSpeakPart23) {
    if (!routeKey) return false;
    if (isSpeakPart23) return entryConflictsWithPart23Route(e, routeKey);
    if (isMockMulti) return false;
    const pKey = entryPKey(e);
    return Boolean(pKey && passageKeysConflict(routeKey, pKey));
  }

  const getMessageHandler = (name) => tryRun(() => {
    const h = window.webkit?.messageHandlers?.[name];
    return typeof h?.postMessage === "function" ? h : null;
  }, null, "ipc_handler_lookup");

  const lowerPathnameOf = (rawUrl) => lower(resolveUrl(rawUrl || safeHref())?.pathname);
  const isNonCaptureListPathname = (p) => {
    const n = normalizeRoutePathname(p).replace(RE_TRAILING_SLASH, "") || "/";
    return (
      isCatalogPathname(n) ||
      /^\/ielts\/(?:my|user|account|history|records?)(?:\/|$)/.test(n) ||
      /(?:^|\/)(?:list|history|records)(?:\/|$)/.test(n)
    );
  };
  const isEndSummaryRoute = (rawUrl) => /\/end(\/|$)/.test(lowerPathnameOf(rawUrl));
  const isSummaryHubRoute = (rawUrl) => /\/ielts\/(?:mock|newmock|paper)\/result(\/|$)/.test(lowerPathnameOf(rawUrl));
  const isResultRoute = (rawUrl) => {
    const p = lowerPathnameOf(rawUrl);
    return Boolean(p) && !isCatalogPathname(p) && !isNonCaptureListPathname(p) &&
      /\/(?:result|analysis|write\/report|report|(?:listen|read|write)\/detail)(\/|$)/.test(p);
  };
  const isAutoCaptureResultRoute = (rawUrl) => {
    const p = lowerPathnameOf(rawUrl);
    return Boolean(p) && !isCatalogPathname(p) && !isNonCaptureListPathname(p) &&
      isResultRoute(rawUrl) && !isEndSummaryRoute(rawUrl) && !isSummaryHubRoute(rawUrl);
  };
  const isDedicatedWritingResultRoute = (rawUrl) => {
    const p = normPathOf(rawUrl);
    return Boolean(p) && !isNonCaptureListPathname(p) && (
      /\/ielts\/write\/(?:result|report|detail)(?:\/|$)/.test(p) ||
      /\/analysis\/write(?:\/|$)/.test(p) ||
      /\/ielts\/(?:mock|newmock|paper)\/(?:analysis\/)?write\/(?:result|report|analysis|detail)(?:\/|$)/.test(p)
    );
  };
  const isDedicatedSpeakingResultRoute = (rawUrl) => {
    const p = normPathOf(rawUrl);
    return Boolean(p) && !isNonCaptureListPathname(p) && (
      /\/ielts\/speak\/(?:result|report|analysis|detail)(?:\/|$)/.test(p) ||
      /\/analysis\/speak(?:\/|$)/.test(p) ||
      /\/ielts\/(?:mock|newmock|paper)\/(?:analysis\/)?speak\/(?:result|report|analysis|detail)(?:\/|$)/.test(p)
    );
  };
  function isWritingAnswerToResultTransition(prevHref, nextHref) {
    if (!prevHref || !nextHref) return false;
    const prevPath = normPathOf(prevHref);
    const nextPath = normPathOf(nextHref);
    if (!/\/write\/answer(?:\/|$)/.test(prevPath)) return false;
    if (!isDedicatedWritingResultRoute(nextHref)) return false;
    const prevEntity = extractPrimaryRouteId(prevHref);
    const nextEntity = extractPrimaryRouteId(nextHref);
    if (prevEntity && nextEntity) return prevEntity === nextEntity;
    if (/\/write\/report(?:\/|$)/.test(nextPath)) return true;
    const prevRid = extractRouteResultId(prevHref);
    const nextRid = extractRouteResultId(nextHref);
    return Boolean(prevRid && nextRid && prevRid === nextRid);
  }
  const isCrossNsPair = (a, b) => {
    if (!a || !b || a === b) return false;
    const aNum = RE_DIGITS_ONLY.test(a), other = aNum ? b : a;
    return aNum !== RE_DIGITS_ONLY.test(b) && (other.includes("ielts") || other.includes("_"));
  };
  const isMockMultiPath = (p) =>
    /\/ielts\/(?:mock|newmock|paper)(?:\/|$)|\/analysis\/(?:listen|read|write|speak)(?:\/|$)/.test(p);
  const isMockMultiPartRoute = (rawUrl) => isMockMultiPath(normPathOf(rawUrl));

  function isEligibleForAutoCaptureFailure(rawUrl) {
    const href = rawUrl || safeHref();
    const parsed = resolveUrl(href);
    const normPath = parsed ? normalizeRoutePathname(parsed.pathname) : "";
    const host = lower(parsed?.hostname);
    if (!normPath || (host && !KOOLEARN_HOSTS.has(host)) || /(?:^|\/)(?:login|sso|signin|auth)(?:\/|\.|$)/.test(normPath) ||
      isCatalogPathname(normPath) || isEndSummaryRoute(href) || isSummaryHubRoute(href)) return false;
    return isAutoCaptureResultRoute(href) || route.writingSubmit || route.speakingSubmit;
  }

  const PAGE_KIND_RULES = [
    [/\/write\/report(?:\/|$)/, "writing_report"], [/\/analysis\/write(?:\/|$)/, "mock_writing_analysis"],
    [/\/write\/(?:result|detail)(?:\/|$)/, "writing_result"], [/\/speak\/answer(?:\/|$)/, "speaking_answer"],
    [/\/ielts\/speak\/[^/]+\.html$/i, "speaking_detail"], [/\/analysis\/listen(?:\/|$)/, "mock_listening_analysis"],
    [/\/analysis\/read(?:\/|$)/, "mock_reading_analysis"], [/\/analysis(?:\/|$)/, "mock_analysis"],
    [/\/listen\/(?:result|detail)(?:\/|$)/, "listening_result"], [/\/read\/(?:result|detail)(?:\/|$)/, "reading_result"],
    [/\/result(?:\/|$)/, "result"], [/\/report(?:\/|$)/, "report"],
  ];

  const routeFailurePrefix = (rawUrl) => {
    const href = rawUrl || safeHref();
    const key = canonicalPageIdentity(href) || canonicalRouteUrl(href);
    return key ? `${key}::` : "";
  };

  const hasEmittedFailureForPrefix = (prefix) => {
    if (!prefix) return false;
    for (const k of autoCaptureFailureEmittedKeys) if (k.startsWith(prefix)) return true;
    return false;
  };

  function clearAutoCaptureFailureKeysForRoute(rawUrl, fingerprints) {
    const prefix = routeFailurePrefix(rawUrl);
    const fps = Array.from(fingerprints || []);
    for (const key of Array.from(autoCaptureFailureEmittedKeys)) {
      if ((prefix && key.startsWith(prefix)) || fps.some((fp) => fp && key.endsWith(`::${fp}`))) {
        autoCaptureFailureEmittedKeys.delete(key);
      }
    }
  }

  function emitAutoCaptureFailed(reason, fingerprint, retries, errorDetail) {
    const handler = getMessageHandler("ieltsWorkbenchAutoCapture");
    const currentUrl = safeHref();
    if (!handler || !isEligibleForAutoCaptureFailure(currentUrl)) return false;
    const fp = String(fingerprint || route.dispatchedFp || "").trim();
    const prefix = routeFailurePrefix(currentUrl);
    const dedupKey = `${prefix}${fp}`;
    if (autoCaptureFailureEmittedKeys.has(dedupKey) ||
      (fp ? autoCaptureFailureEmittedKeys.has(prefix) : hasEmittedFailureForPrefix(prefix))) {
      return false;
    }
    autoCaptureFailureEmittedKeys.add(dedupKey);
    capCollectionSize(autoCaptureFailureEmittedKeys, 64);
    const normPath = normPathOf(currentUrl);
    const pageKind = PAGE_KIND_RULES.slice(0, 3).find(([re]) => re.test(normPath))?.[1] ||
      (route.writingSubmit || /\/write\/answer(?:\/|$)/.test(normPath) ? "writing_submit" : "") ||
      (route.speakingSubmit ? "speaking_submit" : "") ||
      PAGE_KIND_RULES.slice(3).find(([re]) => re.test(normPath))?.[1] || inferSkillHint(currentUrl, "", []) || "unknown";
    const detail = errorDetail == null ? "" : tryRun(() => {
      const msg = typeof errorDetail === "string" ? errorDetail
        : strVal(errorDetail?.message)
          ? `${strVal(errorDetail.name) && errorDetail.name !== "Error" ? `${errorDetail.name}: ` : ""}${errorDetail.message}`
          : String(errorDetail);
      return sanitizeErrorText(msg, 240);
    }, "");
    const payload = makeBaseTelemetry(route.triggerSource, {
      event: "autoCaptureFailed",
      reason: AUTO_CAPTURE_FAILURE_REASONS.has(reason) ? reason : "incomplete_exhausted",
      url: String(currentUrl || ""), pageKind: String(pageKind || ""), fingerprint: fp, retries: Number(retries || 0),
      ...(detail ? { detail } : {}),
    });
    try { handler.postMessage(payload); return true; }
    catch (err) { recordBridgeError("ipc_auto_capture_failed", err); return false; }
  }

  function reportBridgeException(err, fallbackRetries = 0, stage = "bridge_exception") {
    recordBridgeError(stage, err);
    if (!isEligibleForAutoCaptureFailure(safeHref())) return;
    const fp = route.dispatchedFp || "";
    const retries = fp ? incompleteRetryCountByFp.get(fp) || 0 : fallbackRetries;
    emitAutoCaptureFailed("bridge_exception", fp, retries, err);
  }

  const isActivePracticeMediaRoute = (rawUrl) => {
    const p = normPathOf(rawUrl);
    return Boolean(p) && !isCatalogPathname(p) && (
      /^\/ielts\/(?:listen|read|write|speak)\/(?:(?:answer|result|lyric|report|analysis|detail)(?:\/|$)|[^/]+\.html$)/i.test(p) ||
      /^\/ielts\/(?:mock|newmock|paper)\/(?:test|answer|result|analysis|detail)(?:\/|$)/.test(p) ||
      /\/analysis\/(?:listen|read|write|speak)(?:\/|$)/.test(p)
    );
  };

  const routeMatchesResultId = (rid, ctx) =>
    Boolean(rid && ((ctx?.resultId && rid === ctx.resultId) || (ctx?.resultId2 && rid === ctx.resultId2)));
  const hasConflictingResultId = (rid, ctx, skipMockMulti = false) => Boolean(
    rid && ctx && !ctx.isSpeakPart23 && !(skipMockMulti && ctx.isMockMulti) &&
    (ctx.resultId || ctx.resultId2) && !routeMatchesResultId(rid, ctx)
  );

  function isExactResultIdMatchedEntry(entry, ctx) {
    if (!entry || !ctx || !isObjectiveResultUrl(lower(entry.url))) return false;
    return routeMatchesResultId(entryRid(entry), ctx);
  }

  function isEntryResultResponse(entry, threshold, allowExact, ctx) {
    if (!entry) return false;
    const u = lower(entry.url);
    const stale = threshold > 0 && typeof entry.__seq === "number" && entry.__seq <= threshold;
    const exactMatch = allowExact && (
      isExactResultIdMatchedEntry(entry, ctx) ||
      (isWritingSubmitEntry(entry, u) && Boolean(ctx?.entityId && entry.__entityId === ctx.entityId))
    );
    if (stale && !exactMatch) return false;
    const href = ctx?.href || safeHref();
    const writingReadAllowed = isWritingReadUrl(u, false) &&
      (route.writingSubmit || isDedicatedWritingResultRoute(href) || u.includes("writing/report")) &&
      writingApiResponseHasEssay(entry.body, entry.request_body, true, true);
    const spkRec = extractSpeakingRecordings(u, entry.request_body, entry.body);
    const speakAllowed = Boolean(spkRec?.items.length && (
      spkRec.kind !== "speaking_my_record" || route.speakingSubmit || isDedicatedSpeakingResultRoute(href)
    ));
    return isObjectiveResultUrl(u) || isWritingSubmitEntry(entry, u) || writingReadAllowed || speakAllowed;
  }

  function hasCachedResultResponse(minSeq) {
    const threshold = typeof minSeq === "number" ? minSeq : 0;
    const href = safeHref();
    if (isEndSummaryRoute(href) || isSummaryHubRoute(href)) return false;
    const ctx = buildCurrentRouteContext(href);
    const allowExact = isAutoCaptureResultRoute(href);
    const hasConflictRid = (entry) => hasConflictingResultId(entryRid(entry), ctx, true);

    for (let i = networkCache.length - 1; i >= 0; i -= 1) {
      const entry = networkCache[i];
      if (!entry || hasConflictRid(entry)) continue;
      const exactMatch = allowExact && isExactResultIdMatchedEntry(entry, ctx);
      if (ctx?.key && (!exactMatch || ctx.isSpeakPart23) &&
        entryConflictsForPayload(entry, ctx.key, ctx.isMockMulti, ctx.isSpeakPart23)) continue;
      const meta = getEntryMeta(entry);
      if (meta && ctx && metaConflictsWithCurrentRoute(meta, ctx)) continue;
      if (isEntryResultResponse(entry, threshold, allowExact, ctx)) return true;
    }
    return forEachRoutePinnedEntry(
      ctx,
      (entry) => isEntryResultResponse(entry, threshold, allowExact, ctx),
      { checkPart23: true, includeResultId2: true, skipEntry: hasConflictRid }
    );
  }

  function classifyNetworkAutoTrigger(parsedUrl, reqBodyParsed, respBody) {
    if (!parsedUrl) return null;
    const href = safeHref();
    if (isNonCaptureListPathname(normPathOf(href))) return null;
    const target = lower(`${parsedUrl.pathname || ""}${parsedUrl.search || ""}`);
    if (target.includes("saveusernote")) return isFormalWritingSubmit(parsedUrl, reqBodyParsed, respBody) ? "writing_submit" : null;
    const spk = extractSpeakingRecordings(parsedUrl.href, reqBodyParsed, respBody);
    if (spk) {
      if (!spk.items.length) return null;
      if (spk.kind === "speaking_my_record") {
        return route.speakingSubmit || isDedicatedSpeakingResultRoute(href) ? spk.kind : null;
      }
      return spk.kind;
    }
    if (isObjectiveResultUrl(target)) {
      if (isEndSummaryRoute(href) || isSummaryHubRoute(href)) return null;
      return target.includes("getmockreport") ? "mock_report" : "objective_result";
    }
    if (isWritingReadUrl(target, false)) {
      const allowedRoute = route.writingSubmit || isDedicatedWritingResultRoute(href) || target.includes("writing/report");
      if (!allowedRoute) return null;
      return writingApiResponseHasEssay(respBody, reqBodyParsed, true, true) ? "writing_result" : null;
    }
    if (isQuestionEndpointUrl(target, false)) return isAutoCaptureResultRoute(href) || hasCachedResultResponse(0) ? "question_data" : null;
    return target.includes("getieltstreename") && isAutoCaptureResultRoute(href) && (route.ready || hasCachedResultResponse(0))
      ? "tree_name" : null;
  }

  function stopResultDomObserver(clearPending) {
    if (clearPending) pendingVis.resultDom = false;
    if (resultDomObserverPendingReadyHandler) {
      tryRun(() => doc()?.removeEventListener?.("DOMContentLoaded", resultDomObserverPendingReadyHandler));
      resultDomObserverPendingReadyHandler = null;
    }
    stopFlaggedSub("resultDom", "result_dom");
    clearTimers("resultDomStop", "resultDomDebounce");
    pendingResultMutationNodes.clear();
  }

  const domHasFullObjectiveRows = (dom) =>
    Array.isArray(dom?.question_rows) && dom.question_rows.length >= 10 && dom.question_rows.some((r) => r?.correct_answer);

  function computeCompletenessTier(payload) {
    if (!isObj(payload)) return 0;
    const dom = payload.dom || {};
    const skill = payload.skill_hint || "unknown";
    const title = cleanSourceTestTitle(dom.title || "");
    const hasSpecificTitle = Boolean(title) && !isCoarseBookOnlyTitle(title);
    const routeUrl = String(payload.source_url || "");
    const routeKey = payloadRouteKeyOf(payload);
    const isMockMulti = isMockMultiPartRoute(routeUrl);
    const isSpeakPart23 = isSpeakingPart23Route(routeUrl);
    const sig = { result: false, question: false, rich: false, wEssay: false, wPrompt: false, spkRec: false };

    const absorbQuestionSignals = (qInfo, checkLyricAndAudio) => {
      sig.question = true;
      const stem = stemOf(qInfo);
      if (stem.length > 40) sig.wPrompt = true;
      if (stem.length > 200) sig.rich = true;
      const hasRichMedia = checkLyricAndAudio
        ? (qInfo.lyric?.length > 0 && (Array.isArray(qInfo.lyric) || (typeof qInfo.lyric === "string" && qInfo.lyric.length > 40))) ||
          (Array.isArray(qInfo.question?.lyric) && qInfo.question.lyric.length > 0) || collectAudioUrlsFromObject(qInfo).length > 0
        : qInfo.audio_urls?.length > 0;
      if (hasRichMedia) sig.rich = true;
    };

    for (const e of combinePayloadEntries(payload)) {
      if (!e?.url || entryConflictsForPayload(e, routeKey, isMockMulti, isSpeakPart23)) continue;
      const u = lower(e.url);
      if (isObjectiveResultUrl(u) || u.includes("listtestresult")) sig.result = true;
      if (extractSpeakingRecordings(u, e.request_body, e.body)?.items.length) sig.spkRec = true;
      if (isQuestionEndpointUrl(u, true)) {
        const qInfo = unwrapQuestionInfo(e.body);
        if (qInfo) absorbQuestionSignals(qInfo, true);
        else sig.question = true;
      }
      if ((isWritingReadUrl(u, true) && writingApiResponseHasEssay(e.body, e.request_body, false)) || isWritingSubmitEntry(e, u)) {
        sig.wEssay = true;
      }
    }
    if (isObj(dom.next_data_question)) absorbQuestionSignals(dom.next_data_question, false);

    const tierOf = (a, b, full) => (a && b && full && hasSpecificTitle ? 3 : a && b ? 2 : a || route.ready ? 1 : 0);
    if (skill === "writing" || sig.wEssay || Boolean(dom.writing?.essay_text)) {
      return tierOf(sig.wEssay || Boolean(dom.writing?.essay_text), sig.wPrompt || Boolean(dom.writing?.prompt_text), true);
    }
    if (skill === "speaking" || sig.spkRec) {
      return tierOf(
        sig.spkRec || Boolean(dom.speaking?.recorded_audio_urls?.length),
        sig.question || Boolean(dom.next_data_speaking_list?.length), true
      );
    }
    const domFull = domHasFullObjectiveRows(dom);
    const hasRich = sig.rich || Boolean(dom.transcripts?.length || dom.observed_audio_urls?.length);
    return tierOf(sig.result || domFull, sig.question || domFull, hasRich);
  }

  function extractNormalizedWritingEssayHash(payload) {
    if (!isObj(payload)) return "";
    const routeKey = payloadRouteKeyOf(payload);
    const isMockMulti = isMockMultiPartRoute(String(payload.source_url || ""));
    const skip = (e) => entryConflictsForPayload(e, routeKey, isMockMulti, false);
    const text =
      findWritingEssayInList(asArr(payload.network_cache), { skip, formalSubmit: true }) ||
      findWritingEssayInList(asArr(payload.pinned_cache), { skip, formalSubmit: true }) ||
      (payload.dom?.writing?.essay_text ? normalizeWritingEssayForFingerprint(payload.dom.writing.essay_text) : "");
    return text ? fnv1aHex(text) : "";
  }

  const extractTimestampFromRecordingUrl = (urlStr) => {
    const m = String(urlStr || "").match(RE_SPEAK_TS);
    const ms = m ? parseInt(m[1], 10) : 0;
    return Number.isFinite(ms) && ms > 0 ? ms : 0;
  };

  function extractSpeakingRecordingMapFromEntries(entries, routeUrl, routeKey) {
    const byCode = new Map();
    const isPart23 = isSpeakingPart23Route(routeUrl || "");
    const lowerRouteKey = lower(routeKey);
    for (const entry of asArr(entries)) {
      if (!entry?.url || entryConflictsForPayload(entry, lowerRouteKey, false, isPart23)) continue;
      for (const cand of extractSpeakingRecordings(entry.url, entry.request_body, entry.body, entry.timestamp)?.items || []) {
        const prev = byCode.get(cand.code);
        const samePriBetter = prev && cand.priority === prev.priority && (
          (cand.timeMs > 0 && (prev.timeMs <= 0 || cand.timeMs >= prev.timeMs)) || (cand.timeMs <= 0 && prev.timeMs <= 0)
        );
        if (!prev || cand.priority > prev.priority || samePriBetter) byCode.set(cand.code, cand);
      }
    }
    return byCode;
  }

  function extractSpeakingRecordingSig(payload) {
    if (!isObj(payload)) return "";
    const byCode = extractSpeakingRecordingMapFromEntries(
      combinePayloadEntries(payload), String(payload.source_url || ""), payloadRouteKeyOf(payload)
    );
    if (byCode.size > 0) return fnv1aHex(Array.from(byCode.keys()).sort().map((c) => `${c}=${byCode.get(c).url}`).join("|"));
    const domUrls = payload.dom?.speaking?.recorded_audio_urls;
    return Array.isArray(domUrls) && domUrls.length > 0 ? fnv1aHex(domUrls.slice().sort().join("|")) : "";
  }

  function extractPartTokenFromObject(obj, rawUrl) {
    const tokenFromCode = (code) => {
      const pm = code.match(/(?:_[ps]|part\s*|passage\s*|section\s*)([1-4])\b/i);
      return pm ? `part:${pm[1]}` : `code:${lower(code)}`;
    };
    if (isObj(obj)) {
      const num = parseInt(String(obj.part ?? obj.section ?? obj.passage ?? "").trim(), 10);
      if (Number.isFinite(num) && num >= 1 && num <= 4) return `part:${num}`;
      const serial = cleanText(obj.serialNumber || obj.questionCode || "");
      if (serial) return tokenFromCode(serial);
      const tm = cleanText(`${obj.questionName || ""} ${obj.ieltsName || ""}`).match(/\b(?:part|section|passage)\s*([1-4])\b/i);
      if (tm) return `part:${tm[1]}`;
      const idVal = String(obj.id ?? obj.questionId ?? "").trim();
      if (idVal) return `id:${lower(idVal)}`;
    }
    const parsed = rawUrl ? resolveUrl(rawUrl) : null;
    if (!parsed) return "";
    const qCode = qParamOf(parsed, ["questionCode"]);
    const qId = !qCode ? qParamOf(parsed, ["id", "questionId", "paperId"]) : "";
    return qCode ? tokenFromCode(qCode) : qId ? `id:${lower(qId)}` : lower(`url:${parsed.pathname}${parsed.search}`);
  }

  function countScoredQuestionsFromPart(partObj, partKey, seenChildKeys) {
    const children = !isObj(partObj) ? [] : [
      partObj.question?.children, partObj.questionInfo?.question?.children,
      partObj.questionInfo?.children, partObj.children, partObj.questionList,
    ].find(Array.isArray) || [];
    let count = 0;
    children.forEach((child, i) => {
      if (!isObj(child)) return;
      const qInfo = isObj(child.questionInfo) ? child.questionInfo : child;
      const qObj = isObj(qInfo.question) ? qInfo.question : qInfo;
      const rawKey = qInfo.serialNumber || qInfo.childQuestionCode || qInfo.questionCode || qInfo.questionId ||
        qInfo.childQuestionId || qInfo.id || child.serialNumber || child.childQuestionCode || child.id || "";
      const childKey = rawKey !== "" ? lower(String(rawKey).trim()) : `${partKey}#${i}`;
      if (seenChildKeys.has(childKey)) return;
      seenChildKeys.add(childKey);
      const validVal = qObj?.validation?.valid_response?.value;
      if (Array.isArray(validVal) && validVal.length) count += validVal.length;
      else if ((typeof validVal === "string" && validVal.trim()) ||
        (child.q_num ?? child.qNum ?? child.correct_answer ?? child.correctAnswer) !== undefined) count += 1;
    });
    return count;
  }

  function computeLoadedQuestionCoverage(payload) {
    if (!isObj(payload)) return { partCount: 0, partKeys: [], questionCount: 0 };
    const dom = isObj(payload.dom) ? payload.dom : {};
    const partKeys = new Set();
    const seenChildKeys = new Set();
    let questionCount = 0;
    const hasContent = (obj, qCount, checkLyric) =>
      qCount > 0 || stemOf(obj).length > 40 || (checkLyric && obj.lyric?.length > 0) || collectAudioUrlsFromObject(obj).length > 0;

    function absorbQuestionRoot(rootObj, rawUrl) {
      if (!isObj(rootObj)) return;
      for (const k of ["parts", "sectionList", "materials"]) {
        if (!Array.isArray(rootObj[k]) || !rootObj[k].length) continue;
        let absorbed = false;
        rootObj[k].forEach((partObj, j) => {
          if (!isObj(partObj)) return;
          const pKey = extractPartTokenFromObject(partObj, "") || `part:${j + 1}`;
          const qCount = countScoredQuestionsFromPart(partObj, pKey, seenChildKeys);
          if (!hasContent(partObj, qCount, false)) return;
          partKeys.add(pKey);
          questionCount += qCount;
          absorbed = true;
        });
        if (absorbed) return;
      }
      const pKey = extractPartTokenFromObject(rootObj, rawUrl);
      const qCount = countScoredQuestionsFromPart(rootObj, pKey || "part:1", seenChildKeys);
      if (pKey && hasContent(rootObj, qCount, true)) partKeys.add(pKey);
      questionCount += qCount;
    }

    const routeUrl = String(payload.source_url || "");
    const routeKey = payloadRouteKeyOf(payload);
    const isMockMulti = isMockMultiPartRoute(routeUrl);
    const isSpeakPart23 = isSpeakingPart23Route(routeUrl);
    for (const e of combinePayloadEntries(payload)) {
      if (!e?.url || !isObj(e.body) || !isQuestionEndpointUrl(lower(e.url), true)) continue;
      if (entryConflictsForPayload(e, routeKey, isMockMulti, isSpeakPart23)) continue;
      if (Array.isArray(e.body.data) && e.body.data.length) {
        e.body.data.forEach((item, j) => isObj(item) && absorbQuestionRoot(item, `${e.url}#part=${j + 1}`));
      } else absorbQuestionRoot(unwrapQuestionInfo(e.body), e.url);
    }
    if (isObj(dom.next_data_question)) absorbQuestionRoot(dom.next_data_question, routeUrl);
    if (partKeys.size === 0) {
      for (const r of asArr(dom.question_rows)) {
        const p = Number(r?.part);
        if (Number.isFinite(p) && p >= 1 && p <= 4) partKeys.add(`part:${p}`);
      }
    }
    return {
      partCount: partKeys.size, partKeys: Array.from(partKeys).sort(),
      questionCount: Math.max(questionCount, asArr(dom.question_rows).length),
    };
  }

  function computePayloadStructuralHash(fingerprint, payload, precomputedCov) {
    if (!isObj(payload)) return "";
    return tryRun(() => {
      const dom = isObj(payload.dom) ? payload.dom : {};
      const rows = asArr(dom.question_rows);
      const transcripts = asArr(dom.transcripts);
      const w = isObj(dom.writing) ? dom.writing : null;
      const apiWHash = extractNormalizedWritingEssayHash(payload);
      const wSig = w || apiWHash ? [
        String(w?.prompt_text || "").length, String(w?.essay_text || "").length,
        w?.essay_text ? fnv1aHex(normalizeWritingEssayForFingerprint(w.essay_text)) : "", apiWHash, w?.word_count || 0, w?.image_url || "",
      ].join(":") : "";
      const cov = isObj(precomputedCov) ? precomputedCov : computeLoadedQuestionCoverage(payload);
      const net = asArr(payload.network_cache);
      const pinned = asArr(payload.pinned_cache);
      const fmt = (list) =>
        list.filter(Boolean).map((e) => `${e.method || ""}:${canonicalRouteUrl(e.url || "")}:${e.status || ""}`).join("|");
      const excerpt = String(dom.text_excerpt || "");
      return fnv1aHex([
        fingerprint, canonicalRouteUrl(payload.source_url || payload.url || ""), payload.skill_hint || "", dom.title || "", dom.score_summary || "",
        excerpt.length, excerpt.slice(0, 64), excerpt.slice(-64),
        rows.length, rows.filter(Boolean).map((r) => `${r.q_num || ""}:${r.user_answer || ""}:${r.correct_answer || ""}`).join("|"),
        transcripts.length, transcripts.reduce((s, t) => s + String(t || "").length, 0),
        wSig, extractSpeakingRecordingSig(payload), `${cov.partCount}:${cov.questionCount}:${cov.partKeys.join(",")}`,
        asArr(dom.observed_audio_urls).length, net.length, fmt(net), pinned.length, fmt(pinned),
      ].join("\u001F"));
    }, "", "payload_hash");
  }

  function serializePayloadBounded(payload) {
    if (!isObj(payload) || !isObj(payload.dom)) return JSON.stringify(payload);
    const parts = [];
    let domPartIndex = -1;
    for (const key of Object.keys(payload)) {
      if (key === "dom") {
        domPartIndex = parts.length;
        parts.push("");
        continue;
      }
      const valJson = JSON.stringify(payload[key]);
      if (valJson !== undefined) parts.push(`${JSON.stringify(key)}:${valJson}`);
    }
    const assemble = (domObj) => {
      const domJson = JSON.stringify(domObj);
      if (domPartIndex >= 0) parts[domPartIndex] = domJson !== undefined ? `"dom":${domJson}` : "";
      return `{${parts.filter(Boolean).join(",")}}`;
    };
    let payloadJson = assemble(payload.dom);
    if (payloadJson.length > MAX_POST_MESSAGE_BYTES) {
      recordTrimmedExcerpt();
      payloadJson = assemble({
        ...payload.dom,
        text_excerpt: String(payload.dom.text_excerpt || "").slice(0, 8000),
      });
    }
    return payloadJson;
  }

  function postAutoCaptureMessage(handler, fingerprint, payload, telemetryMeta, precomputedCov) {
    const structuralHash = computePayloadStructuralHash(fingerprint, payload, precomputedCov);
    if (structuralHash && lastPostedSnapshotHashByFp.get(fingerprint) === structuralHash) return "deduped";
    const baseCaptureMs = Math.max(0, Number(telemetryMeta?.js_capture_ms ?? payload?.bridge_telemetry?.js_capture_ms ?? 0));
    const stringifyStartMs = safePerfNow();
    const buildTel = (payloadBytes) => makeBaseTelemetry(telemetryMeta?.trigger_source, {
      js_retries: Number(telemetryMeta?.js_retries || 0),
      completeness_tier: Number(telemetryMeta?.completeness_tier || 0),
      js_capture_ms: roundMs(baseCaptureMs + Math.max(0, safePerfNow() - stringifyStartMs)),
      payload_bytes: payloadBytes,
    });
    const send = (msg) => {
      handler.postMessage(msg);
      if (fingerprint && structuralHash) touchLru(lastPostedSnapshotHashByFp, fingerprint, structuralHash, 64);
      return "posted";
    };
    try {
      const payloadJson = serializePayloadBounded(payload);
      return send(`{"source_fingerprint":${JSON.stringify(fingerprint)},"bridge_telemetry":${JSON.stringify(buildTel(payloadJson.length))},"payload":${payloadJson}}`);
    } catch (err) {
      recordBridgeError("ipc_serialize_or_post", err);
      try { return send({ source_fingerprint: fingerprint, bridge_telemetry: buildTel(0), payload }); }
      catch (postErr) { recordBridgeError("ipc_post_fallback", postErr); return "error"; }
    }
  }

  const TRIVIAL_MUTATION_CLASS_RE =
    /(?:^|[\s_-])(?:time|timer|clock|countdown|progress|duration|tooltip|popover|hover|ripple|caret|cursor|selection)(?:$|[\s_-]|__)/i;
  const isDocumentHidden = () => doc()?.visibilityState === "hidden";

  function isTrivialMutationNode(node) {
    if (!node) return true;
    if (node.nodeType === 3) return !String(node.nodeValue || "").trim();
    if (!isEl(node) || HIDDEN_TAG_NAMES.has(upperTag(node))) return true;
    if (node.id === HIGHLIGHT_STYLE_ID || node.id === "ielts-wb-pure-style" || node.id === "ielts-wb-geist-font") return true;
    if (node.getAttribute?.("data-ielts-wb-clutter") === "1" || node.getAttribute?.(HIGHLIGHT_ANON_ATTR) === "1" ||
      upperTag(node) === HIGHLIGHT_ANON_WRAPPER_TAG_UPPER || lower(node.getAttribute?.("aria-hidden")) === "true") return true;
    return node.childElementCount === 0 && typeof node.className === "string" && TRIVIAL_MUTATION_CLASS_RE.test(node.className);
  }

  function startResultDomObserverIfNeeded() {
    const d = doc();
    if (!isAutoCaptureResultRoute(safeHref()) || !getMessageHandler("ieltsWorkbenchAutoCapture")) return;
    if (!hasTimer("resultDomStop") && !route.accepted) {
      setTimer("resultDomStop", RESULT_DOM_OBSERVER_CAP_MS, () => {
        const wasActive = activeObs.resultDom, hidden = isDocumentHidden(), onResult = isAutoCaptureResultRoute(safeHref());
        stopResultDomObserver();
        if (!onResult) return;
        if (hidden) pendingVis.resultDom = true;
        else if (!route.accepted && !route.dispatchedFp) emitAutoCaptureFailed(wasActive ? "dom_observer_timeout" : "readiness_timeout", "", 0);
      });
    }
    if (activeObs.resultDom || typeof MutationObserver !== "function" || !d) return;
    if (!d.body) {
      if (!resultDomObserverPendingReadyHandler && typeof d.addEventListener === "function") {
        resultDomObserverPendingReadyHandler = () => {
          resultDomObserverPendingReadyHandler = null;
          if (isAutoCaptureResultRoute(safeHref()) && !route.accepted) startResultDomObserverIfNeeded();
        };
        try { d.addEventListener("DOMContentLoaded", resultDomObserverPendingReadyHandler, { once: true }); }
        catch (err) { recordBridgeError("result_observer_ready", err); resultDomObserverPendingReadyHandler = null; }
      }
      return;
    }
    const flushMutations = () => {
      if (!isAutoCaptureResultRoute(safeHref())) return stopResultDomObserver(true);
      if (deferOnHidden("resultDom", () => pendingResultMutationNodes.clear()) || !pendingResultMutationNodes.size) return;
      const sawResultNode = Array.from(pendingResultMutationNodes).some((node) =>
        isConnectedEl(node) && (/(?:question|answer|result|lyric|stem|text-box)/.test(lower(node.className)) || node.tagName === "TEXTAREA" ||
          Boolean(node.querySelector?.('.question-item, input[id^="titleNum"], [class*="my-answer"], [class*="stem-question"]')))
      );
      pendingResultMutationNodes.clear();
      if (sawResultNode && !hasTimer("autoCapture")) scheduleAutoCaptureCheck(AUTO_CAPTURE_DEBOUNCE_MS, true, 0, "dom_mutation");
    };
    try {
      startFlaggedSub("resultDom", "result_dom", (records) => {
        if (!isAutoCaptureResultRoute(safeHref())) return stopResultDomObserver(true);
        if (deferOnHidden("resultDom")) return;
        let collected = false;
        for (const rec of records) {
          if (!isChildListRec(rec) || !rec.addedNodes?.length) continue;
          for (const node of rec.addedNodes) {
            if (!isEl(node) || isTrivialMutationNode(node)) continue;
            if (pendingResultMutationNodes.size < 64) pendingResultMutationNodes.add(node);
            collected = true;
          }
        }
        if (collected) setTimer("resultDomDebounce", RESULT_DOM_OBSERVER_DEBOUNCE_MS, flushMutations);
      });
    } catch (err) { recordBridgeError("result_observer_start", err); stopFlaggedSub("resultDom", "result_dom"); }
  }

  const QUICK_STRUCTURED_DOM_SELECTOR = [
    ".question-item", 'input[id^="titleNum"]', '[class*="question-wrap"][data-qnum]', '[class*="choice-item"][data-qnum]',
    clsSel(["my-answer", "stem-question", "style_my-answer-list__", "essay"]),
    ".writing-prompt", '[class*="write"] [class*="stem"]', '[class*="answer"] [class*="text-box"]', "textarea",
  ].join(", ");

  const hasQuickStructuredDomReadinessHint = () =>
    Boolean(extractCurrentNextDataResult()) ||
    Boolean(doc() && tryRun(() => safeQueryFirst(QUICK_STRUCTURED_DOM_SELECTOR) || safeQueryFirst("table tr td"), null, "dom_readiness_hint"));

  function scheduleBackoffOrStop(allowBackoff, currentUrl, effectiveRetryIndex) {
    if (allowBackoff && isAutoCaptureResultRoute(currentUrl) && effectiveRetryIndex < AUTO_CAPTURE_BACKOFF_DELAYS.length) {
      return setTimer("autoCapture", AUTO_CAPTURE_BACKOFF_DELAYS[effectiveRetryIndex], () =>
        attemptAutoCapture(true, effectiveRetryIndex + 1, "backoff_retry")
      );
    }
    if (isDocumentHidden() && isAutoCaptureResultRoute(currentUrl)) pendingVis.resultDom = true;
    if (!isAutoCaptureResultRoute(currentUrl)) stopResultDomObserver();
  }

  function attemptAutoCapture(allowBackoffOrReason, retryIndex, triggerSource) {
    if (isAttemptingAutoCapture) return;
    isAttemptingAutoCapture = true;
    const isManual = allowBackoffOrReason === "manual_retry", allowBackoff = isManual || Boolean(allowBackoffOrReason);
    const retryIdx = typeof retryIndex === "number" ? retryIndex : 0;
    try {
      const trigger = String(triggerSource || (isManual ? "manual_retry" : route.triggerSource || "unknown"));
      if (trigger && trigger !== "unknown") route.triggerSource = trigger;
      const handler = getMessageHandler("ieltsWorkbenchAutoCapture");
      if (!handler) return;
      const currentUrl = safeHref();
      if ((!route.ready && !isAutoCaptureResultRoute(currentUrl)) || isEndSummaryRoute(currentUrl) || isSummaryHubRoute(currentUrl)) return stopResultDomObserver(true);
      if (!(route.ready || hasCachedResultResponse(route.enteredSeq)) && !isManual && !hasQuickStructuredDomReadinessHint()) return scheduleBackoffOrStop(allowBackoff, currentUrl, retryIdx);
      const captureStartMs = safePerfNow(), captured = captureWithMetrics(), payload = captured.payload, captureExecMs = Math.max(0, safePerfNow() - captureStartMs), dom = payload.dom;
      const domReady = isObj(dom) && (domHasFullObjectiveRows(dom) || Boolean(dom.writing?.prompt_text && dom.writing?.essay_text));
      const ready = route.ready || hasCachedResultResponse(route.enteredSeq) || Boolean(isAutoCaptureResultRoute(payload.source_url) && (domReady || extractCurrentNextDataResult(payload.source_url)));
      if (!ready) return scheduleBackoffOrStop(allowBackoff, currentUrl, retryIdx);
      const fp = payload.source_fingerprint;
      if (!fp) return clearTimer("autoCapture");
      const aliasKey = canonicalAliasKeyFromFp(fp);
      if (isManual) { clearFpState(fp); clearAutoCaptureFailureKeysForRoute(currentUrl, [fp]); }
      const tier = Math.max(1, captured.tier), cov = captured.cov;
      const essayHash = extractNormalizedWritingEssayHash(payload), spkSig = extractSpeakingRecordingSig(payload);
      const prevFpTier = dispatchedTierByFp.get(fp) || 0, prevAliasTier = aliasKey ? dispatchedTierByAlias.get(aliasKey) || 0 : 0;
      const prevTier = Math.max(prevFpTier, prevAliasTier);
      const prevFpCov = lastDispatchedCoverageByFp.get(fp) || null, prevAliasCov = aliasKey ? lastDispatchedCoverageByAlias.get(aliasKey) || null : null;
      const prevPartKeysSet = new Set([...asArr(prevFpCov?.partKeys), ...asArr(prevAliasCov?.partKeys)]);
      const prevCov = prevFpCov || prevAliasCov ? {
        tier: Math.max(prevFpCov?.tier || 0, prevAliasCov?.tier || 0),
        partCount: Math.max(prevFpCov?.partCount || 0, prevAliasCov?.partCount || 0, prevPartKeysSet.size),
        partKeys: Array.from(prevPartKeysSet).sort(),
        questionCount: Math.max(prevFpCov?.questionCount || 0, prevAliasCov?.questionCount || 0),
        essayHash: prevFpCov?.essayHash || prevAliasCov?.essayHash || "",
        speakingRecordingSig: prevFpCov?.speakingRecordingSig || prevAliasCov?.speakingRecordingSig || "",
      } : null;
      const hasNewPartKey = Boolean(prevCov && cov.partKeys.some((pk) => pk && !prevPartKeysSet.has(pk)));
      const unionPartKeys = Array.from(new Set([...prevPartKeysSet, ...cov.partKeys])).sort();
      const improved = Boolean(
        hasNewPartKey ||
        (prevCov && (unionPartKeys.length > prevCov.partCount || cov.partCount > prevCov.partCount || cov.questionCount > prevCov.questionCount)) ||
        (route.writingSubmit && essayHash && prevCov?.essayHash && essayHash !== prevCov.essayHash) ||
        (spkSig && (!prevCov || prevCov.speakingRecordingSig !== spkSig))
      );
      const settleObs = (t) => { if (t >= 3 && !isMockMultiPartRoute(currentUrl)) stopResultDomObserver(true); else if (!activeObs.resultDom) clearTimer("resultDomStop"); };
      route.dispatchedFp = fp; clearTimer("autoCapture");
      if (!isManual && prevTier >= tier && !improved) {
        if (acceptedFingerprints.has(fp) || (aliasKey && acceptedAliases.has(aliasKey))) route.accepted = true;
        return settleObs(prevTier);
      }
      const nextTier = Math.max(prevTier, tier);
      const nextCov = {
        tier: nextTier, partCount: Math.max(prevCov?.partCount || 0, cov.partCount, unionPartKeys.length),
        partKeys: unionPartKeys,
        questionCount: Math.max(prevCov?.questionCount || 0, cov.questionCount),
        essayHash: essayHash || prevCov?.essayHash || "", speakingRecordingSig: spkSig || prevCov?.speakingRecordingSig || "",
      };
      touchDispatchedTierCov(fp, aliasKey, nextTier, nextCov);
      if (isManual || improved) lastPostedSnapshotHashByFp.delete(fp);
      const jsRetries = Math.max(retryIdx, incompleteRetryCountByFp.get(fp) || 0);
      const st = postAutoCaptureMessage(handler, fp, payload, { js_retries: jsRetries, trigger_source: trigger, completeness_tier: nextTier, js_capture_ms: captureExecMs }, cov);
      if (st === "error") {
        route.dispatchedFp = "";
        restoreMapEntry(dispatchedTierByFp, fp, prevFpTier > 0 ? prevFpTier : undefined);
        restoreMapEntry(lastDispatchedCoverageByFp, fp, prevFpCov || undefined);
        if (aliasKey) { restoreMapEntry(dispatchedTierByAlias, aliasKey, prevAliasTier > 0 ? prevAliasTier : undefined); restoreMapEntry(lastDispatchedCoverageByAlias, aliasKey, prevAliasCov || undefined); }
        return emitAutoCaptureFailed("bridge_exception", fp, jsRetries, "postMessage_failed");
      }
      settleObs(nextTier);
    } catch (err) { clearTimer("autoCapture"); reportBridgeException(err, retryIdx, "attempt_auto_capture"); }
    finally { isAttemptingAutoCapture = false; }
  }

  function scheduleAutoCaptureCheck(delayMs, allowBackoff, retryIndex, triggerSource) {
    if (!getMessageHandler("ieltsWorkbenchAutoCapture")) return;
    if (triggerSource) route.triggerSource = String(triggerSource);
    setTimer("autoCapture", delayMs, () => attemptAutoCapture(allowBackoff, retryIndex, triggerSource));
  }

  const fpMatchesId = (fp, id) => Boolean(id && (fp.endsWith(`:${id}`) || fp.includes(`:${id}:`)));

  function collectRouteFingerprints(currentUrl, maps) {
    const out = new Set(route.dispatchedFp ? [route.dispatchedFp] : []);
    const rid = extractRouteResultId(currentUrl);
    if (rid) for (const m of maps) for (const fp of m.keys()) if (fpMatchesId(fp, rid)) out.add(fp);
    return out;
  }

  function notifyAutoCaptureResult(fingerprint, status) {
    const fp = String(fingerprint || "").trim(), st = lower(status).trim();
    if (!fp) return;
    const aliasKey = canonicalAliasKeyFromFp(fp), currentUrl = safeHref();
    const dispatchedFp = route.dispatchedFp || "";
    const dispatchedAlias = dispatchedFp ? canonicalAliasKeyFromFp(dispatchedFp) : "";
    const fpMatchesDispatched = Boolean(dispatchedFp && (
      fp === dispatchedFp ||
      dispatchedFp.startsWith(`${fp}:`) || fp.startsWith(`${dispatchedFp}:`) ||
      (aliasKey && dispatchedAlias && (aliasKey === dispatchedAlias || dispatchedAlias.startsWith(`${aliasKey}:`) || aliasKey.startsWith(`${dispatchedAlias}:`)))
    ));
    const matchesCurrentRoute = fpMatchesDispatched || !dispatchedFp ||
      fpMatchesId(fp, extractRouteResultId(currentUrl)) || fpMatchesId(fp, extractPrimaryRouteId(currentUrl));

    if (st === "accepted" || st === "deferred") {
      if (st === "accepted") {
        incompleteRetryCountByFp.delete(fp);
        if (fpMatchesDispatched && dispatchedFp !== fp) incompleteRetryCountByFp.delete(dispatchedFp);
        clearAutoCaptureFailureKeysForRoute(currentUrl, fpMatchesDispatched ? [fp, dispatchedFp] : [fp]);
      }
      acceptedFingerprints.add(fp); capCollectionSize(acceptedFingerprints, 128);
      if (aliasKey) { acceptedAliases.add(aliasKey); capCollectionSize(acceptedAliases, 128); }
      if (fpMatchesDispatched && dispatchedFp !== fp) {
        acceptedFingerprints.add(dispatchedFp); capCollectionSize(acceptedFingerprints, 128);
        if (dispatchedAlias) { acceptedAliases.add(dispatchedAlias); capCollectionSize(acceptedAliases, 128); }
      }
      if (matchesCurrentRoute) { route.accepted = true; if (!activeObs.resultDom) clearTimer("resultDomStop"); }
      return;
    }
    if (st !== "incomplete") return;
    const retryCount = incompleteRetryCountByFp.get(fp) || 0;
    if (retryCount >= MAX_INCOMPLETE_RETRIES) {
      clearTimer("autoCapture"); stopResultDomObserver();
      return emitAutoCaptureFailed("incomplete_exhausted", fp, retryCount);
    }
    touchLru(incompleteRetryCountByFp, fp, retryCount + 1, 64);
    clearDispatchedTierCov(fp, aliasKey, true);
    if (fpMatchesDispatched && dispatchedFp !== fp) clearDispatchedTierCov(dispatchedFp, dispatchedAlias, true);
    const incompleteRouteKey = canonicalPageIdentity(currentUrl) || canonicalRouteUrl(currentUrl);
    if (incompleteRouteKey) lastSpeakingMyRecordSigByRoute.delete(incompleteRouteKey);
    if ((isAutoCaptureResultRoute(currentUrl) || route.writingSubmit || route.speakingSubmit) && !hasTimer("autoCapture")) {
      scheduleAutoCaptureCheck(AUTO_CAPTURE_BACKOFF_DELAYS[retryCount], true, retryCount + 1, "incomplete_retry");
    }
  }

  function resetFingerprint(fingerprint) {
    const fp = fingerprint != null ? String(fingerprint).trim() : "";
    if (fp) { clearFpState(fp); clearAutoCaptureFailureKeysForRoute(safeHref(), [fp]); return; }
    FP_RESET_MAPS.forEach((c) => c.clear()); ALIAS_RESET_MAPS.forEach((c) => c.clear()); autoCaptureFailureEmittedKeys.clear();
    lastSpeakingMyRecordSigByRoute.clear();
  }

  function retryAutoCapture() {
    const currentUrl = safeHref();
    clearTimer("autoCapture"); stopResultDomObserver(true); route.accepted = false;
    const retryRouteKey = canonicalPageIdentity(currentUrl) || canonicalRouteUrl(currentUrl);
    if (retryRouteKey) lastSpeakingMyRecordSigByRoute.delete(retryRouteKey);
    const fps = collectRouteFingerprints(currentUrl, FP_RESET_MAPS);
    fps.forEach(clearFpState);
    const rid = extractRouteResultId(currentUrl);
    if (rid) for (const m of ALIAS_RESET_MAPS) for (const k of Array.from(m.keys())) if (fpMatchesId(k, rid)) m.delete(k);
    clearAutoCaptureFailureKeysForRoute(currentUrl, fps);
    route.dispatchedFp = "";
    if (isAutoCaptureResultRoute(currentUrl)) startResultDomObserverIfNeeded();
    attemptAutoCapture("manual_retry", 0, "manual_retry");
    return true;
  }

  function flushPendingAutoCaptureBeforeLeave(prevHref, nextHref) {
    if (!hasTimer("autoCapture") || !route.ready) return;
    if (route.writingSubmit && isWritingAnswerToResultTransition(prevHref || safeHref(), nextHref || "")) {
      clearTimer("autoCapture");
      return;
    }
    attemptAutoCapture(false, 0, "page_leave_flush");
  }
  const READY_NETWORK_TRIGGER_KINDS = new Set(["objective_result", "mock_report", "writing_result", "speaking_result"]);

  function onRelevantNetworkResponseCached(parsedUrl, reqBodyParsed, respBody, info, entry) {
    const currentUrl = safeHref();
    const ctx = buildCurrentRouteContext(currentUrl);
    if (!ctx || ctx.isCatalog || isNonCaptureListPathname(normPathOf(currentUrl))) return;
    const reqKey = lower(info?.reqKey || "").trim();
    const curKey = lower(ctx.key || "").trim();
    if (reqKey && curKey && passageKeysConflict(curKey, reqKey)) return;
    if (entry) {
      const meta = getEntryMeta(entry);
      if (meta && metaConflictsWithCurrentRoute(meta, ctx)) return;
      if (hasConflictingResultId(entryRid(entry), ctx, true)) return;
      if (!ctx.isMultiEntity && ctx.entityId && entry.__entityId &&
        entry.__entityId !== ctx.entityId && !isCrossNsPair(ctx.entityId, entry.__entityId)) return;
      if (typeof info?.seq === "number" && route.enteredSeq > 0 && info.seq <= route.enteredSeq) {
        const sameRouteOrId = (reqKey && curKey && reqKey === curKey) || entryMatchesCtxIds(entry, ctx, true);
        if (!sameRouteOrId) return;
      }
    } else if (reqKey && curKey && reqKey !== curKey && typeof info?.seq === "number" && route.enteredSeq > 0 && info.seq <= route.enteredSeq) {
      return;
    }
    const kind = classifyNetworkAutoTrigger(parsedUrl, reqBodyParsed, respBody);
    if (!kind) return;
    if (kind === "speaking_my_record") {
      const routeSigKey = ctx.key || canonicalRouteUrl(currentUrl);
      const pinnedForRoute = getPinnedEntriesRaw([]);
      const byCode = extractSpeakingRecordingMapFromEntries(pinnedForRoute.concat(networkCache), currentUrl, ctx.key || "");
      for (const cand of extractSpeakingRecordings(parsedUrl.href, reqBodyParsed, respBody)?.items || []) {
        const prev = byCode.get(cand.code);
        const samePriBetter = prev && cand.priority === prev.priority && (
          (cand.timeMs > 0 && (prev.timeMs <= 0 || cand.timeMs >= prev.timeMs)) || (cand.timeMs <= 0 && prev.timeMs <= 0)
        );
        if (!prev || cand.priority > prev.priority || samePriBetter) byCode.set(cand.code, cand);
      }
      const spkRecSig = byCode.size > 0
        ? fnv1aHex(Array.from(byCode.keys()).sort().map((c) => `${c}=${byCode.get(c).url}`).join("|"))
        : "";
      if (!spkRecSig || (routeSigKey && lastSpeakingMyRecordSigByRoute.get(routeSigKey) === spkRecSig)) return;
      if (routeSigKey) touchLru(lastSpeakingMyRecordSigByRoute, routeSigKey, spkRecSig, 64);
    }
    const cands = collectRouteFingerprints(currentUrl, [incompleteRetryCountByFp]);
    if (cands.size > 0) clearAutoCaptureFailureKeysForRoute(currentUrl, cands);
    for (const fp of cands) {
      const count = incompleteRetryCountByFp.get(fp) || 0;
      if (!count) continue;
      incompleteRetryCountByFp.delete(fp);
      if (count >= MAX_INCOMPLETE_RETRIES) clearDispatchedTierCov(fp, canonicalAliasKeyFromFp(fp));
    }
    if (kind === "writing_submit") route.writingSubmit = true;
    else if (kind === "speaking_submit") route.speakingSubmit = true;
    if (kind === "writing_submit" || kind === "speaking_submit" || READY_NETWORK_TRIGGER_KINDS.has(kind) ||
      (kind === "speaking_my_record" && isDedicatedSpeakingResultRoute(currentUrl))) {
      route.ready = true;
    }
    scheduleAutoCaptureCheck(AUTO_CAPTURE_DEBOUNCE_MS, isAutoCaptureResultRoute(currentUrl), 0, `network:${kind}`);
  }

  function triggerPracticeMediaDiscovery() {
    discoverAndReportMediaFromCachedEntries();
    discoverAndReportMediaFromDOM();
    clearTimer("mediaDiscovery");
    if (getActiveMediaHandler(safeHref())) setTimer("mediaDiscovery", MEDIA_DISCOVERY_HYDRATION_DELAY_MS, discoverAndReportMediaFromDOM);
  }

  function armResultRouteCapture(trigger, skipIfTimer) {
    if (!skipIfTimer || !hasTimer("autoCapture")) scheduleAutoCaptureCheck(AUTO_CAPTURE_DEBOUNCE_MS, true, 0, trigger);
    startResultDomObserverIfNeeded();
  }

  function handleRouteChange(prevHref, nextHref, triggerSource) {
    const effectiveTrigger = String(triggerSource || "route_change");
    try {
      const before = String(prevHref || lastObservedHref || ""), after = String(nextHref || safeHref() || "");
      const routeChanged = canonicalRouteUrl(before) !== canonicalRouteUrl(after);
      if (routeChanged) safeRun(() => flushPendingAutoCaptureBeforeLeave(before, after), "route_leave_flush");
      lastObservedHref = after;
      safeRun(() => { clearSelectionAll(false); clearTimer("highlightPostAction"); }, "route_clear_selection");
      if (routeChanged) {
        clearTimers("autoCapture", "mediaDiscovery", "loginDomDebounce");
        pendingVis.hlRestore = pendingVis.loginDom = false;
        stopResultDomObserver(true); resetRouteBridgeDiagnostics();
        route = freshRoute(nextSequence, effectiveTrigger);
        autoCaptureFailureEmittedKeys.clear(); reportedMediaUrls.clear();
        safeRun(() => {
          loginRoute = freshLoginRoute();
          invalidateLoginOverlayCache();
          unsubscribeObserver(containerObserverEntries, "login_containers");
          enforceCacheHeapBudget(syncStickyMetaKey(after));
          scheduleHighlightRestoreForCurrentPage();
          if (authApiState?.logged_in === true && isAllowedPracticeHostNow() && !/\/(?:sso\/)?logout(?:\.do|\/|$)/.test(normPathOf(after))) {
            authApiState = { ...authApiState, routeKey: currentAuthRouteKey() };
            postLoginStateToHost(true, "authoritative", `${authApiState.source}:spa_route`, authApiState.reason);
          }
          startLoginObservers(LOGIN_OBSERVER_HYDRATION_CAP_MS, lastPostedLoginValue !== true || loginRoute.dxPortalOpen);
          scheduleDebouncedLoginDomCheck(effectiveTrigger);
        }, "route_reset_state");
      }
      if (isAutoCaptureResultRoute(after)) {
        if (routeChanged || (!route.accepted && !route.dispatchedFp)) armResultRouteCapture(effectiveTrigger, !routeChanged);
      } else { clearTimer("autoCapture"); stopResultDomObserver(); }
      safeRun(() => (isActivePracticeMediaRoute(after) ? triggerPracticeMediaDiscovery() : clearTimer("mediaDiscovery")), "route_media_discovery");
    } catch (err) { reportBridgeException(err, 0, "route_change"); }
  }

  function syncRouteFromHost(href) {
    try {
      const liveHref = safeHref(), explicitHref = strVal(href).trim();
      const targetHref = resolveUrl(explicitHref || liveHref)?.href || explicitHref || liveHref;
      if (!targetHref || (explicitHref && liveHref && canonicalRouteUrl(liveHref) !== canonicalRouteUrl(targetHref))) return false;
      safeRun(() => recordActivityRouteChange(lastActivityHref, targetHref, "host_sync"), "activity_host_sync");
      const routeChanged = canonicalRouteUrl(lastObservedHref) !== canonicalRouteUrl(targetHref);
      const needsUnsettledSync = isAutoCaptureResultRoute(targetHref) && !(
        route.accepted || Boolean(route.dispatchedFp) || hasTimer("autoCapture") || activeObs.resultDom ||
        hasTimer("resultDomStop") || pendingVis.resultDom || hasEmittedFailureForPrefix(routeFailurePrefix(targetHref))
      );
      if (!routeChanged && !needsUnsettledSync) return false;
      handleRouteChange(lastObservedHref, targetHref, "host_route_sync");
      return true;
    } catch (err) { reportBridgeException(err, 0, "host_route_sync"); return false; }
  }

  const isSettledLoginConfidence = (c) => c === "dom_positive" || c === "dom_header_logout" || c === "authoritative";

  function installLifecycleListeners() {
    const onColdLoad = () => {
      const href = safeHref();
      if (isAutoCaptureResultRoute(href)) armResultRouteCapture("cold_load", true);
      if (isActivePracticeMediaRoute(href)) triggerPracticeMediaDiscovery();
      const coldLogin = checkAndReportLoginState("cold_load");
      startLoginObservers(LOGIN_OBSERVER_HYDRATION_CAP_MS, !(coldLogin && isSettledLoginConfidence(coldLogin.confidence)));
    };
    tryRun(() => {
      const d = doc();
      if (d) {
        if (d.readyState === "loading") {
          d.addEventListener?.("DOMContentLoaded", onColdLoad, { once: true });
          window.addEventListener?.("load", onColdLoad, { once: true });
        } else onColdLoad();
        d.addEventListener?.("visibilitychange", () => {
          if (isDocumentHidden()) {
            clearTimer("loginDomDebounce");
            if (hasTimer("loginHydrationStop")) { clearTimer("loginHydrationStop"); if (activeObs.loginHydration) pendingVis.loginStop = true; }
            safeRun(() => flushPendingActivityAndQueue("visibility_hidden"), "activity_vis_flush");
            return;
          }
          const take = (k) => { const v = pendingVis[k]; pendingVis[k] = false; return v; };
          if (take("loginStop") && activeObs.loginHydration) armLoginHydrationStopTimer();
          if (take("resultDom") && isAutoCaptureResultRoute(safeHref())) armResultRouteCapture("visibility_resume", true);
          if (take("hlRestore")) scheduleHighlightRestoreForCurrentPage();
          if (take("loginDom")) checkAndReportLoginState("visibility_resume");
        });
      }
      window.addEventListener?.("pagehide", () => {
        safeRun(() => flushPendingActivityAndQueue("pagehide"), "activity_pagehide_flush");
        flushPendingAutoCaptureBeforeLeave(); clearSelectionSnapshot(); invalidateNormalizedTextMapCache(); clearTimer("loginDomDebounce");
        stopLoginHydrationObserver(); unsubscribeObserver(containerObserverEntries, "login_containers");
        stopFlaggedSub("loginPortal", "login_portal", (id) => unsubscribeObserver(bodyPortalSubscribers, id));
        unsubscribeObserver(bodyPortalSubscribers, "activity_login_overlay");
        invalidateLoginOverlayCache();
      });
      window.addEventListener?.("beforeunload", () => {
        safeRun(() => flushPendingActivityAndQueue("beforeunload"), "activity_beforeunload_flush");
      });
      window.addEventListener?.("error", (e) => sampleGlobalError("window_error", e?.error || null, e?.filename, e?.message));
      window.addEventListener?.("unhandledrejection", (e) => sampleGlobalError("unhandled_rejection", e?.reason, "", strVal(e?.reason)));
    }, undefined, "lifecycle_install");
  }

  const isAllowedPracticeHostNow = () =>
    tryRun(() => KOOLEARN_HOSTS.has(lower(resolveUrl(safeHref())?.hostname)), false);
  const currentAuthRouteKey = () => {
    const p = resolveUrl(safeHref());
    return p ? `${lower(p.pathname)}${p.search || ""}` : "";
  };

  function classifyAuthEndpoint(parsedUrl) {
    if (!parsedUrl) return null;
    const protocol = lower(parsedUrl.protocol);
    const host = lower(parsedUrl.hostname);
    if ((protocol !== "https:" && protocol !== "http:") || !AUTH_SIGNAL_HOSTS.has(host)) return null;
    const path = lower(parsedUrl.pathname);
    if (/\/(?:sso\/)?logout(?:\.do|\/|$)/.test(path)) return "logout";
    if (
      /\/(?:chuguoapi\/(?:base\/user\/(?:getinfo|getuserinfo)|ielts\/(?:userinfo\/cardinfo|user\/info))|logininfo|api\/(?:base\/)?user\/(?:getinfo|info|logininfo))(?:\/|$)/.test(path)
    ) return "auth_info";
    return KOOLEARN_HOSTS.has(host) && path.includes("/chuguoapi/") ? "chuguo_api" : null;
  }

  const hasPositiveUserIdentity = (obj) => isPlainObj(obj) && (
    ["userId", "userid", "user_id", "uid", "ssoUserId", "accountId"].some((k) => {
      const v = obj[k];
      return typeof v === "number" ? Number.isFinite(v) && v > 0
        : typeof v === "string" && Boolean(v.trim()) && !/^(?:0|null|undefined|false)$/i.test(v.trim());
    }) ||
    ["username", "userName", "nickName", "nickname", "loginName"].some((k) =>
      typeof obj[k] === "string" && Boolean(obj[k].trim()) && !/^(?:null|undefined)$/i.test(obj[k].trim())
    )
  );
  const numericField = (val) => typeof val === "number" && Number.isFinite(val) ? val
    : typeof val === "string" && /^\d+$/.test(val.trim()) ? parseInt(val.trim(), 10) : null;
  const hasLoginFlag = (obj, val) => obj.isLogin === val || obj.login === val || obj.loggedIn === val;
  const ALLOWED_LOGIN_REASONS = new Set([
    "api_401", "api_7206", "api_logout", "api_not_login", "api_auth_info",
    "dom_logged_in", "dom_logged_out", "dom_api_conflict", "dom_loading", "dom_unknown",
    "non_koolearn", "poll_unresolved", "cookie_change",
  ]);
  const normalizeLoginReason = (raw, fallback = "unknown") => {
    const key = lower(String(raw || "")).trim();
    return ALLOWED_LOGIN_REASONS.has(key) ? key : fallback;
  };
  const makeLoginResult = (logged_in, state, confidence, source, reason) => ({
    logged_in, state, confidence, source,
    reason: normalizeLoginReason(reason, logged_in === true ? "dom_logged_in" : logged_in === false ? "dom_logged_out" : "dom_unknown"),
  });

  function evaluateAuthInfoPayload(body, endpointKind) {
    if (!isPlainObj(body)) return null;
    const st = numericField(body.status);
    const cd = numericField(body.code);
    const data = isPlainObj(body.data) ? body.data : null;
    const nonZero = (st !== null && st !== 0 && st !== 200) || (cd !== null && cd !== 0 && cd !== 200);
    if (st === 7206 || cd === 7206) return { loggedIn: false, reason: "api_7206" };
    if (st === 401 || cd === 401) return { loggedIn: false, reason: "api_401" };
    if (
      hasLoginFlag(body, false) || (data && hasLoginFlag(data, false)) ||
      (nonZero && NOT_LOGIN_MESSAGE_RE.test(String(body.message || body.msg || "")))
    ) return { loggedIn: false, reason: "api_not_login" };
    if (endpointKind !== "auth_info") return null;
    const isTransient = (v) => v === 601 || v === 602 || v === 403 || (v !== null && v >= 500);
    const isOkCode = (st === null && cd === null) || st === 0 || st === 200 || cd === 0 || cd === 200;
    if (isTransient(st) || isTransient(cd) || !isOkCode) return null;
    if (hasLoginFlag(body, true)) return { loggedIn: true, reason: "api_auth_info" };
    if (data) {
      return hasLoginFlag(data, true) || hasPositiveUserIdentity(data)
        ? { loggedIn: true, reason: "api_auth_info" }
        : Object.keys(data).length === 0 ? { loggedIn: false, reason: "api_not_login" } : null;
    }
    if (Object.prototype.hasOwnProperty.call(body, "data") && (body.data === null || body.data === "")) {
      return { loggedIn: false, reason: "api_not_login" };
    }
    return hasPositiveUserIdentity(body) ? { loggedIn: true, reason: "api_auth_info" } : null;
  }

  function postLoginStateToHost(loggedIn, confidence, source, reason) {
    if (typeof loggedIn !== "boolean") return;
    const routeKey = currentAuthRouteKey();
    const sameRoute = Boolean(routeKey && routeKey === lastPostedLoginRouteKey);
    const isFinalFalse =
      !loggedIn && (confidence === "authoritative" || confidence === "dom_header_logout" || confidence === "dom_logout_transition");
    const allowSpaReemit = !sameRoute && (isSettledLoginConfidence(confidence) || confidence === "dom_logout_transition");
    const dedup = !allowSpaReemit && (
      (loggedIn && lastPostedLoginValue === true) ||
      (!loggedIn && lastPostedLoginValue === false && (lastPostedLoginWasFinalFalse || !isFinalFalse))
    );
    const handler = !dedup ? getMessageHandler("ieltsWorkbenchLoginState") : null;
    if (!handler) return;
    lastPostedLoginValue = loggedIn;
    lastPostedLoginWasFinalFalse = isFinalFalse;
    lastPostedLoginRouteKey = routeKey;
    const fallbackReason = loggedIn ? "dom_logged_in" : "dom_logged_out";
    const msg = {
      logged_in: loggedIn,
      confidence: String(confidence || "none"),
      source: String(source || "bridge"),
      reason: normalizeLoginReason(reason, fallbackReason),
    };
    tryRun(() => handler.postMessage(msg), undefined, "ipc_login_state");
  }

  function recordApiAuthSignal(loggedIn, source, reason) {
    if (typeof loggedIn !== "boolean") return;
    authSignalSeq += 1;
    let resolvedReason = normalizeLoginReason(reason, loggedIn ? "api_auth_info" : "api_not_login");
    if (!loggedIn) {
      loginRoute.everDomPositive = false;
      if (detectLoginStateFromDOM().confidence === "dom_positive") {
        loginRoute.domPositive = true;
        loginRoute.domPositiveSeq = authSignalSeq - 1;
        if (resolvedReason === "api_not_login") resolvedReason = "dom_api_conflict";
      }
    }
    authApiState = {
      logged_in: loggedIn, source: String(source || "api_auth"), reason: resolvedReason,
      routeKey: currentAuthRouteKey(), seq: authSignalSeq,
    };
    postLoginStateToHost(loggedIn, "authoritative", authApiState.source, resolvedReason);
    if (loggedIn && !loginRoute.dxPortalOpen) stopLoginHydrationObserver();
  }

  function inspectAuthJsonBody(parsedUrl, authKind, statusCode, jsonBody) {
    if (!authKind || handleNonRelevantAuthStatus(authKind, Number(statusCode || 0)) || !isObj(jsonBody)) return;
    const verdict = evaluateAuthInfoPayload(jsonBody, authKind);
    if (verdict !== null) {
      recordApiAuthSignal(verdict.loggedIn, authKind === "auth_info" ? "api_auth_info" : "api_not_login", verdict.reason);
    }
  }

  function isElementHiddenBySite(el) {
    const isDomLike = (n) => n && (n.nodeType === undefined || n.nodeType === 1);
    if (!isDomLike(el)) return true;
    const isPurifierCont = (n) => Boolean(
      isDomLike(n) && ((typeof n.className === "string" && PURIFIER_HIDDEN_CONTAINER_RE.test(n.className)) ||
        n.getAttribute?.("data-ielts-wb-clutter") === "1")
    );
    const insidePurifier = walkAncestors(el.parentElement, 10, isPurifierCont);
    for (let cur = el, d = 0; isDomLike(cur) && d < 10; d += 1, cur = cur.parentElement) {
      if (cur !== el && isPurifierCont(cur)) break;
      if (cur.hidden === true || hasHiddenDomAttr(cur, false) || hasHiddenInlineStyle(cur, true, true)) return true;
      if (typeof cur.className === "string" && SITE_HIDE_CLASS_RE.test(cur.className)) return true;
      const cs = safeComputedStyle(cur, false);
      if (cs && (cs.display === "none" || (!insidePurifier && cs.visibility === "hidden"))) return true;
    }
    return false;
  }

  const hasVisibleElementMatch = (sel, pred) =>
    safeQueryAll(sel).some((el) => el && !isElementHiddenBySite(el) && (!pred || pred(el)));
  const LOGIN_BOX_POSITIVE_SELECTOR =
    '[class*="login-box__"] [class*="portrait__"], [class*="login-box__"] a[href*="/account/"], ' +
    '[class*="login-box__"] a[href*="/ielts/my/"]';

  function detectLoginStateFromDOM() {
    if (!isAllowedPracticeHostNow()) return makeLoginResult(null, "unknown", "none", "non_koolearn", "non_koolearn");
    if (
      hasVisibleElementMatch(LOGIN_POSITIVE_SELECTOR) || hasVisibleElementMatch(LOGIN_BOX_POSITIVE_SELECTOR) ||
      hasVisibleElementMatch('[class*="login-box__"]', (box) => cleanText(box.textContent || "").includes("退出登录"))
    ) return makeLoginResult(true, "logged_in", "dom_positive", "dom_positive", "dom_logged_in");
    if (hasVisibleElementMatch(LOGIN_LOADING_SELECTOR)) {
      return makeLoginResult(null, "loading", "none", "dom_loading_placeholder", "dom_loading");
    }
    const isLoginText = (el) => LOGIN_TEXT_RE.test(cleanText(el.textContent || "").replace(/\s+/g, ""));
    if (hasVisibleElementMatch(LOGIN_HEADER_EXPLICIT_LOGOUT_SELECTOR) ||
      hasVisibleElementMatch(LOGIN_HEADER_GENERIC_LOGOUT_SELECTOR, isLoginText)) {
      return makeLoginResult(false, "logged_out", "dom_header_logout", "dom_header_logout", "dom_logged_out");
    }
    return hasVisibleElementMatch(LOGIN_SIDEBAR_LOGOUT_SELECTOR)
      ? makeLoginResult(false, "logged_out", "dom_sidebar_logout", "dom_sidebar_logout", "dom_logged_out")
      : makeLoginResult(null, "unknown", "none", "dom_unknown", "dom_unknown");
  }

  function detectLoginState() {
    const dom = detectLoginStateFromDOM();
    if (dom.source === "non_koolearn") return dom;
    const apiVal = authApiState && authApiState.routeKey === currentAuthRouteKey() ? authApiState.logged_in : null;
    const authRes = (val, reasonOverride) => makeLoginResult(
      val, val ? "logged_in" : "logged_out", "authoritative", authApiState.source, reasonOverride || authApiState.reason
    );
    const isPositiveNow = dom.confidence === "dom_positive";
    if (isPositiveNow) {
      if (!loginRoute.domPositive) loginRoute.domPositiveSeq = (authSignalSeq += 1);
      loginRoute.everDomPositive = true;
    }
    loginRoute.domPositive = isPositiveNow;
    if (isPositiveNow) return apiVal === false && authApiState.seq > loginRoute.domPositiveSeq ? authRes(false, "dom_api_conflict") : dom;
    if (loginRoute.everDomPositive && (dom.confidence === "dom_header_logout" || dom.confidence === "dom_sidebar_logout")) {
      loginRoute.everDomPositive = false;
      if (apiVal === true) authApiState = null;
      return makeLoginResult(false, "logged_out", "dom_logout_transition", "dom_logout_transition", "dom_logged_out");
    }
    if (apiVal !== null) {
      const domDisagrees = apiVal === true && (dom.confidence === "dom_header_logout" || dom.confidence === "dom_sidebar_logout");
      return authRes(apiVal, domDisagrees ? "dom_api_conflict" : authApiState.reason);
    }
    return dom;
  }

  function checkAndReportLoginState(trigger) {
    const result = detectLoginState();
    attachLoginContainerObservers();
    if (typeof result.logged_in === "boolean") {
      const triggerReason = normalizeLoginReason(trigger, "");
      const diagReason = triggerReason === "cookie_change" || triggerReason === "poll_unresolved" ? triggerReason : result.reason;
      postLoginStateToHost(
        result.logged_in,
        result.confidence,
        trigger ? `${result.source}:${trigger}` : result.source,
        diagReason
      );
      if (!loginRoute.dxPortalOpen && isSettledLoginConfidence(result.confidence)) stopLoginHydrationObserver();
    }
    if ((result.confidence === "dom_sidebar_logout" || result.state === "loading") && !activeObs.loginHydration) {
      startLoginObservers(LOGIN_OBSERVER_HYDRATION_CAP_MS, true);
    }
    return result;
  }

  const checkLoginState = (reason) => checkAndReportLoginState(reason || "manual");
  const clearLoginStopTimer = () => {
    pendingVis.loginStop = false;
    clearTimer("loginHydrationStop");
  };

  function armLoginHydrationStopTimer() {
    clearLoginStopTimer();
    if (!activeObs.loginHydration || deferOnHidden("loginStop")) return;
    const elapsed = loginObserverStartedAt > 0 ? Math.max(0, safePerfNow() - loginObserverStartedAt) : 0;
    setTimer("loginHydrationStop", Math.max(0, loginObserverCapMs - elapsed), () => {
      if (!loginRoute.dxPortalOpen) stopLoginHydrationObserver();
    });
  }

  function stopLoginHydrationObserver() {
    clearLoginStopTimer();
    stopFlaggedSub("loginHydration", "login_hydration");
  }

  function scheduleDebouncedLoginDomCheck(reason) {
    if (!isAllowedPracticeHostNow() || !getMessageHandler("ieltsWorkbenchLoginState")) return;
    clearTimer("loginDomDebounce");
    if (deferOnHidden("loginDom")) return;
    setTimer("loginDomDebounce", LOGIN_OBSERVER_DEBOUNCE_MS, () => {
      if (!deferOnHidden("loginDom")) checkAndReportLoginState(reason || "dom_mutation");
    });
  }

  const isDxLoginElement = (n) => isEl(n) && (/dxlogin/i.test(strVal(n.className)) || /dxlogin/i.test(strVal(n.id)));
  const canObserveLogin = (needBody) =>
    typeof MutationObserver === "function" && Boolean(needBody ? doc()?.body : doc()) &&
    isAllowedPracticeHostNow() && Boolean(getMessageHandler("ieltsWorkbenchLoginState"));

  function attachLoginContainerObservers() {
    if (!canObserveLogin(false)) return;
    const containers = safeQueryAll(LOGIN_CONTAINER_SELECTOR).filter(isConnectedEl);
    if (!containers.length) return;
    const existing = containerObserverEntries.get("login_containers");
    const next = new Set(Array.from(existing?.elements || []).filter(isConnectedEl));
    const prevSize = next.size;
    containers.forEach((c) => next.add(c));
    if (existing && next.size === prevSize) return;
    containerObserverEntries.set("login_containers", {
      elements: next,
      options: { childList: true, subtree: true, attributes: true, attributeFilter: ["class", "style", "hidden", "aria-hidden"] },
      callback: () => scheduleDebouncedLoginDomCheck("auth_container_mutation"),
    });
    syncSharedMutationObserver();
  }

  function startLoginObservers(capMs, includeHydrationObserver) {
    if (!canObserveLogin(true)) return;
    attachLoginContainerObservers();
    if (!activeObs.loginPortal) {
      startFlaggedSub("loginPortal", "login_portal", (records) => {
        const flags = { open: false, close: false, auth: false };
        for (const r of records) {
          for (const [nodes, isAdd] of [[r?.addedNodes, true], [r?.removedNodes, false]]) {
            for (const n of nodes || []) {
              if (isDxLoginElement(n)) flags[isAdd ? "open" : "close"] = true;
              else if (isEl(n) && AUTH_MUTATION_CLASS_RE.test(strVal(n.className))) flags.auth = true;
            }
          }
        }
        if (flags.open) { loginRoute.dxPortalOpen = true; invalidateLoginOverlayCache(); armLoginWatch(); }
        if (flags.close) { loginRoute.dxPortalOpen = false; invalidateLoginOverlayCache(); scheduleDebouncedLoginDomCheck("dxlogin_closed"); }
        else if (flags.auth) scheduleDebouncedLoginDomCheck("portal_auth_mutation");
      }, (id, cb) => subscribeObserver(bodyPortalSubscribers, id, cb), (id) => unsubscribeObserver(bodyPortalSubscribers, id));
    }
    const desiredCap = typeof capMs === "number" && capMs > 0 ? capMs : LOGIN_OBSERVER_HYDRATION_CAP_MS;
    loginObserverStartedAt = safePerfNow();
    loginObserverCapMs = Math.max(desiredCap, loginRoute.dxPortalOpen ? LOGIN_OBSERVER_MODAL_CAP_MS : desiredCap);
    if (includeHydrationObserver === false && !loginRoute.dxPortalOpen) return;
    if (activeObs.loginHydration) return armLoginHydrationStopTimer();
    try {
      const ok = startFlaggedSub("loginHydration", "login_hydration", (records) => {
        const now = safePerfNow();
        if (now > 0 && loginObserverStartedAt > 0 && now - loginObserverStartedAt > loginObserverCapMs && !loginRoute.dxPortalOpen) return stopLoginHydrationObserver();
        if (deferOnHidden("loginDom", () => clearTimer("loginDomDebounce"))) return;
        const hasRel = (nodes, isAdd) => Array.from(nodes || []).some((n) => {
          if (isDxLoginElement(n)) {
            loginRoute.dxPortalOpen = isAdd;
            invalidateLoginOverlayCache();
            if (isAdd) { loginObserverCapMs = LOGIN_OBSERVER_MODAL_CAP_MS; armLoginHydrationStopTimer(); }
            return true;
          }
          if (!isEl(n) || IGNORED_LOGIN_MUTATION_TAGS.has(upperTag(n))) return false;
          const cls = strVal(n.className);
          if (cls && AUTH_MUTATION_CLASS_RE.test(cls)) return true;
          const cc = typeof n.childElementCount === "number" ? n.childElementCount : 0;
          return !(cc === 0 && cls && IGNORED_LOGIN_LEAF_CLASS_RE.test(cls)) && (cc > 0 || upperTag(n) === "BUTTON" || upperTag(n) === "A");
        });
        if (records.some((r) => r && (hasRel(r.addedNodes, true) || hasRel(r.removedNodes, false)))) scheduleDebouncedLoginDomCheck("hydration_mutation");
      });
      if (ok) armLoginHydrationStopTimer();
    } catch (err) { recordBridgeError("login_observer_start", err); stopLoginHydrationObserver(); }
  }

  function armLoginWatch() {
    if (authApiState?.logged_in === false) authApiState = null;
    startLoginObservers(LOGIN_OBSERVER_MODAL_CAP_MS, true);
    return detectLoginState();
  }

  if (isKoolearnOrigin) {
    tryRun(() => {
      if (window.history) {
        const proto = typeof window.History === "function" && window.History.prototype
          ? window.History.prototype : Object.getPrototypeOf(window.history);
        const patchHistory = (name, wrapFn) => {
          const inherited = !Object.prototype.hasOwnProperty.call(window.history, name) &&
            typeof proto?.[name] === "function" && window.history[name] === proto[name];
          if (inherited) try { proto[name] = wrapFn(proto[name]); } catch (_) { window.history[name] = wrapFn(proto[name]); }
          else if (typeof window.history[name] === "function") window.history[name] = wrapFn(window.history[name]);
        };
        for (const isReplace of [false, true]) {
          patchHistory(isReplace ? "replaceState" : "pushState", (origFn) => function wrappedHistoryState() {
            const prev = safeHref();
            const argUrl = arguments.length >= 3 && arguments[2] != null ? String(arguments[2]) : "";
            const candNext = argUrl ? resolveUrl(argUrl)?.href || prev : prev;
            if (!isReplace || (!isSpeakingQueryOnlyReplace(prev, candNext) && candNext !== prev)) {
              safeRun(() => flushPendingAutoCaptureBeforeLeave(prev, candNext), "history_leave_flush");
            }
            if (hasPracticeActivityHandler() && candNext !== prev && sanitizeActivityUrl(candNext) !== lastActivityHref) {
              safeRun(() => flushPendingInputsAndDraftForLeave(prev, "route_leave"), "activity_route_leave");
            }
            const result = origFn.apply(this, arguments);
            const after = safeHref();
            safeRun(() => recordActivityRouteChange(prev, after, isReplace ? "replaceState" : "pushState"), "activity_history_route");
            if (isReplace && isSpeakingQueryOnlyReplace(prev, after)) {
              lastObservedHref = after;
              if (isActivePracticeMediaRoute(after)) discoverAndReportMediaFromDOM();
            } else handleRouteChange(prev, after);
            return result;
          });
        }
      }
      window.addEventListener?.("popstate", () => {
        const prev = lastObservedHref;
        const next = safeHref();
        handleRouteChange(prev, next);
        safeRun(() => recordActivityRouteChange(prev, next, "popstate"), "activity_popstate_route");
      });
      window.addEventListener?.("hashchange", () => {
        safeRun(() => recordActivityRouteChange(lastActivityHref, safeHref(), "hashchange"), "activity_hashchange_route");
      });
    }, undefined, "route_history_patch");
  }

  function handleNonRelevantAuthStatus(authKind, statusCode) {
    const src = authKind === "logout" && statusCode >= 200 && statusCode < 400 ? "api_logout"
      : authKind && statusCode === 401 ? "api_401" : "";
    if (!src) return false;
    recordApiAuthSignal(false, src, src);
    return true;
  }

  function sniffNonRelevantAuthText(authParsedUrl, authKind, status, rawText, parseJson) {
    if (authKind === "chuguo_api" && String(rawText || "").length > AUTH_CHUGUO_SNIFF_MAX_BYTES) return;
    const authJson = typeof parseJson === "function" ? parseJson() : tryParseJson(rawText);
    if (authJson !== null) inspectAuthJsonBody(authParsedUrl, authKind, status, authJson);
  }

  const makeInterceptInfo = (method, reqBody, reqKey, authUrl, authKind, prefetch = false, reqSeq = 0) => ({
    method, reqBody, seq: reqSeq > 0 ? reqSeq : (nextSequence += 1), ts: new Date().toISOString(), reqKey, authUrl, authKind, prefetch,
  });

  function commitInterceptedResponse(parsedUrl, status, jsonBody, info) {
    if (jsonBody === null) return;
    if (info.authKind) inspectAuthJsonBody(info.authUrl, info.authKind, status, jsonBody);
    if (info.prefetch && lower(parsedUrl.pathname).includes("/_next/data/")) {
      return updateStickyMetaFromNetworkEntry(parsedUrl.href, jsonBody, info.seq, info.reqKey);
    }
    const cachedEntry = pushCacheEntry(parsedUrl.href, info.method, status, jsonBody, info.seq, info.ts, info.reqBody, info.reqKey);
    onRelevantNetworkResponseCached(parsedUrl, info.reqBody, jsonBody, info, cachedEntry);
  }

  function inspectNetworkResponse(respUrl, status, contentType, onSniffAuth, onRelevant) {
    const authUrl = resolveUrl(respUrl);
    const authKind = classifyAuthEndpoint(authUrl);
    const parsedUrl = isKoolearnOrigin ? shouldInspectResponse(respUrl, status, contentType) : null;
    if (parsedUrl) return onRelevant(parsedUrl, authUrl, authKind);
    if (!handleNonRelevantAuthStatus(authKind, status) &&
      (authKind === "auth_info" || authKind === "chuguo_api") && status >= 200 && status < 300 && isJsonContentType(contentType)) {
      onSniffAuth(authUrl, authKind);
    }
  }

  function createFetchResponseReader(response) {
    let initiated = false;
    let bodyPromise = null;
    return () => {
      if (!initiated) {
        initiated = true;
        try {
          const cloned = response.clone();
          if (typeof cloned?.text === "function") {
            bodyPromise = Promise.resolve(cloned.text()).then((text) => ({
              text,
              parseJson: createMemoizedJsonParser(() => text),
            }));
          }
        } catch (err) {
          bodyPromise = Promise.reject(err);
        }
      }
      return bodyPromise;
    };
  }

  if (isAuthSignalOrigin && typeof window.fetch === "function" && !window.fetch.__ieltsWbWrapped) {
    const originalFetch = window.fetch;
    const wrappedFetch = function wrappedFetch(input, init) {
      let reqUrl = "", reqMethod = "GET", reqBody = null, reqBodyPromise = null, prefetch = false;
      const reqSeq = (nextSequence += 1);
      const reqKey = isKoolearnOrigin ? canonicalPageIdentity(safeHref()) : "";
      tryRun(() => {
        prefetch = isKoolearnOrigin ? isPrefetchRequest(input, init) : false;
        reqUrl = typeof input === "string" ? input : typeof input?.url === "string" ? input.url : input != null ? String(input) : "";
        reqMethod = String(init?.method || (typeof input?.url === "string" && input.method) || "GET");
        if (isKoolearnOrigin) {
          if (init && init.body !== undefined) reqBody = parseRequestBody(init.body);
          else if (isObj(input)) {
            if (typeof input.clone === "function" && input.body != null) {
              tryRun(() => {
                const reqClone = input.clone();
                if (typeof reqClone?.text === "function") {
                  reqBodyPromise = reqClone.text().then(parseRequestBody).catch((err) => { recordBridgeError("fetch_req_body", err); return null; });
                }
              }, undefined, "net_fetch_req_clone");
            } else if ("body" in input) reqBody = parseRequestBody(input.body);
          }
        }
      }, undefined, "net_fetch_req");
      const resultPromise = originalFetch.apply(this, arguments);
      resultPromise?.then?.((response) => safeRun(() => {
        if (typeof response?.clone !== "function") return;
        const readResponseBody = createFetchResponseReader(response);
        if (isKoolearnOrigin && hasPracticeActivityHandler()) {
          safeRun(() => shadowTapFetchResponse(response, reqUrl, reqMethod, reqBody, reqBodyPromise, readResponseBody), "activity_fetch_tap");
        }
        inspectNetworkResponse(
          response.url || reqUrl, response.status, response.headers?.get?.("content-type") || "",
          (authUrl, authKind) => {
            const len = Number(response.headers?.get?.("content-length") || 0);
            if (authKind === "chuguo_api" && Number.isFinite(len) && len > AUTH_CHUGUO_SNIFF_MAX_BYTES) return;
            const bodyPromise = readResponseBody();
            if (!bodyPromise) return;
            bodyPromise.then(({ text, parseJson }) => sniffNonRelevantAuthText(authUrl, authKind, response.status, text, parseJson))
              .catch((err) => recordBridgeError("fetch_auth_sniff", err));
          },
          (parsedUrl, authUrl, authKind) => {
            const bodyPromise = readResponseBody();
            if (!bodyPromise) return;
            const info = makeInterceptInfo(reqMethod, null, reqKey, authUrl, authKind, prefetch, reqSeq);
            const finish = (entry, finalReq) =>
              commitInterceptedResponse(parsedUrl, response.status, entry.parseJson("net_parse_json"), { ...info, reqBody: finalReq });
            (reqBodyPromise !== null
              ? Promise.all([bodyPromise, reqBodyPromise]).then(([entry, r]) => finish(entry, r || reqBody))
              : bodyPromise.then((entry) => finish(entry, reqBody))
            ).catch((err) => recordBridgeError("fetch_read_body", err));
          }
        );
      }, "fetch_response"), () => {
        if (isKoolearnOrigin && hasPracticeActivityHandler()) {
          safeRun(() => shadowTapFetchFailure(reqUrl, reqMethod, reqBody, reqBodyPromise), "activity_fetch_err");
        }
      });
      return resultPromise;
    };
    wrappedFetch.__ieltsWbWrapped = true;
    window.fetch = wrappedFetch;
  }

  function boundedDeepClone(value, seen, depth, budget) {
    if (value === null || typeof value !== "object") {
      return typeof value === "function" || typeof value === "symbol" ? undefined : value;
    }
    if (depth > 24 || budget.remaining <= 0) return Array.isArray(value) ? [] : {};
    if (seen.has(value)) return seen.get(value);
    budget.remaining -= 1;
    if (value instanceof Date) return new Date(value.getTime());
    if (value instanceof RegExp) return new RegExp(value.source, value.flags);
    if (Array.isArray(value)) {
      const arr = [];
      seen.set(value, arr);
      for (let i = 0; i < value.length && budget.remaining > 0; i += 1) {
        const cloned = boundedDeepClone(value[i], seen, depth + 1, budget);
        arr.push(cloned === undefined ? null : cloned);
      }
      return arr;
    }
    const out = {};
    seen.set(value, out);
    for (const key of Object.keys(value)) {
      if (budget.remaining <= 0) break;
      const cloned = boundedDeepClone(value[key], seen, depth + 1, budget);
      if (cloned !== undefined) out[key] = cloned;
    }
    return out;
  }

  function cloneResponseDeep(raw) {
    if (!isObj(raw)) return null;
    if (typeof structuredClone === "function") {
      try { return structuredClone(raw); } catch (_) {}
    }
    return boundedDeepClone(raw, new WeakMap(), 0, { remaining: 50000 });
  }

  if (isAuthSignalOrigin && typeof window.XMLHttpRequest === "function" && window.XMLHttpRequest.prototype) {
    const xhrProto = window.XMLHttpRequest.prototype, originalOpen = xhrProto.open, originalSend = xhrProto.send;
    if (typeof originalOpen === "function" && typeof originalSend === "function" && !originalOpen.__ieltsWbWrapped) {
      const wrappedOpen = function wrappedOpen(method, url) {
        tryRun(() => { this.__ieltsWbMethod = String(method || "GET").toUpperCase(); this.__ieltsWbUrl = url != null ? String(url) : ""; }, undefined, "net_xhr_open");
        return originalOpen.apply(this, arguments);
      };
      wrappedOpen.__ieltsWbWrapped = true;
      xhrProto.open = wrappedOpen;
      xhrProto.send = function wrappedSend(body) {
        tryRun(() => {
          this.__ieltsWbRequestSeq = (nextSequence += 1);
          this.__ieltsWbRequestBody = isKoolearnOrigin ? parseRequestBody(body) : null;
          this.__ieltsWbRequestPassageKey = isKoolearnOrigin ? canonicalPageIdentity(safeHref()) : "";
          if (this.__ieltsWbListenerAttached || typeof this.addEventListener !== "function") return;
          this.__ieltsWbListenerAttached = true;
          this.addEventListener("load", function onBridgeLoad() {
            safeRun(() => {
              const respType = String(this.responseType || "");
              let hasXhrText = false, cachedXhrText = "";
              const safeXhrText = () => {
                if (!hasXhrText) {
                  hasXhrText = true;
                  cachedXhrText = tryRun(() => String(this.responseText || ""), "");
                }
                return cachedXhrText;
              };
              const parseXhrJson = createMemoizedJsonParser(safeXhrText);
              if (isKoolearnOrigin && hasPracticeActivityHandler()) {
                safeRun(() => shadowTapXhrResponse(this, respType, safeXhrText, parseXhrJson), "activity_xhr_tap");
              }
              inspectNetworkResponse(
                this.responseURL || this.__ieltsWbUrl || "", this.status, this.getResponseHeader?.("content-type") || "",
                (authUrl, authKind) => {
                  if (respType === "json" && isObj(this.response)) inspectAuthJsonBody(authUrl, authKind, this.status, this.response);
                  else if (respType === "" || respType === "text") sniffNonRelevantAuthText(authUrl, authKind, this.status, safeXhrText(), parseXhrJson);
                },
                (parsedUrl, authUrl, authKind) => {
                  let jsonBody = null;
                  if (respType === "json" && isObj(this.response)) {
                    try { jsonBody = cloneResponseDeep(this.response); } catch (err) { recordBridgeError("xhr_clone_response", err); }
                  } else if (respType === "" || respType === "text") jsonBody = parseXhrJson("net_parse_json");
                  commitInterceptedResponse(parsedUrl, this.status, jsonBody, makeInterceptInfo(
                    this.__ieltsWbMethod || "GET", this.__ieltsWbRequestBody || null, this.__ieltsWbRequestPassageKey || "",
                    authUrl, authKind, false, this.__ieltsWbRequestSeq || 0
                  ));
                }
              );
            }, "xhr_load");
          });
          this.addEventListener("error", function onBridgeError() {
            if (isKoolearnOrigin && hasPracticeActivityHandler()) {
              safeRun(() => shadowTapXhrFailure(this), "activity_xhr_err");
            }
          });
        }, undefined, "net_xhr_send");
        return originalSend.apply(this, arguments);
      };
    }
  }

  const safeQueryAll = (selector) => tryRun(() => {
    const d = doc();
    return typeof d?.querySelectorAll === "function" ? Array.from(d.querySelectorAll(selector) || []) : [];
  }, [], "dom_query_all");
  const safeQueryFirst = (selector) =>
    tryRun(() => (typeof doc()?.querySelector === "function" ? doc().querySelector(selector) : safeQueryAll(selector)[0] || null), null, "dom_query_first");
  const firstVisible = (selectors) => {
    for (const sel of selectors) {
      const node = safeQueryFirst(sel);
      if (node && !isHiddenOrClutter(node)) return node;
    }
    return null;
  };
  const cleanText = (raw) => String(raw || "").replace(RE_NBSP, " ").replace(RE_WS, " ").trim();

  const isNodeDirectlyHidden = (node, checkInlineStyleAttr) =>
    HIDDEN_TAG_NAMES.has(upperTag(node)) || hasHiddenDomAttr(node, true) || hasHiddenInlineStyle(node, checkInlineStyleAttr, false);

  function isHiddenOrClutter(el) {
    if (!isEl(el)) return false;
    const d = doc();
    for (let cur = el, depth = 1; isEl(cur) && depth <= 12; depth += 1, cur = cur.parentElement) {
      if (isNodeDirectlyHidden(cur, true)) return true;
      if (depth === 1 && cur !== d?.body && cur !== d?.documentElement) {
        const cs = safeComputedStyle(cur, true);
        if (cs && (cs.display === "none" || cs.visibility === "hidden")) return true;
      }
    }
    return false;
  }

  const CLONE_NOISE_SELECTOR = [
    '[data-ielts-wb-clutter="1"]', "[hidden]", '[aria-hidden="true"]', "script", "style", "noscript", "template",
    "button", '[role="button"]',
    clsSel(["style_operate__", "style_collect", "style_star", "style_vip-", "style_dictionary", "translate", "chinese", "zhtext"]),
  ].join(", ");

  function stripHiddenAndClutterFromClone(el) {
    if (!el || !isRealDomElement(el) || typeof el.cloneNode !== "function" || el.childElementCount === 0) return null;
    if (tryRun(() => typeof el.querySelector === "function" && !el.querySelector(CLONE_NOISE_SELECTOR), false, "dom_clone_strip")) return null;
    return tryRun(() => {
      const clone = el.cloneNode(true);
      for (const n of clone.querySelectorAll?.(CLONE_NOISE_SELECTOR) || []) n?.parentNode?.removeChild(n);
      return clone;
    }, null, "dom_clone_strip");
  }

  function fastText(el, maxChars) {
    if (!el) return "";
    const limit = typeof maxChars === "number" && maxChars > 0 ? maxChars : 0;
    return tryRun(() => {
      const d = doc();
      if (isRealDomElement(el) && el.childElementCount > 0 && typeof d?.createTreeWalker === "function") {
        const nf = typeof NodeFilter !== "undefined" ? NodeFilter : null;
        const walker = d.createTreeWalker(el, nf ? nf.SHOW_ELEMENT | nf.SHOW_TEXT : 5, {
          acceptNode: (n) => !n ? (nf ? nf.FILTER_SKIP : 3)
            : isEl(n) ? (isNodeDirectlyHidden(n, false) ? (nf ? nf.FILTER_REJECT : 2) : (nf ? nf.FILTER_SKIP : 3))
            : n.nodeType === 3 ? (nf ? nf.FILTER_ACCEPT : 1) : (nf ? nf.FILTER_SKIP : 3),
        });
        const chunks = [];
        for (let cur = walker.nextNode(), total = 0; cur; cur = walker.nextNode()) {
          const val = String(cur.nodeValue || "");
          if (!val) continue;
          chunks.push(val);
          if (limit > 0 && (total += val.length) >= limit) break;
        }
        return chunks.join(" ");
      }
      if (typeof el.textContent === "string") return limit > 0 ? el.textContent.slice(0, limit) : el.textContent;
      if (typeof el.innerText === "string") {
        const t = el.innerText;
        return limit > 0 ? t.slice(0, limit) : t;
      }
      return "";
    }, "", "dom_fast_text");
  }

  const elementText = (el, maxChars) => (!el || isHiddenOrClutter(el) ? "" : cleanText(fastText(el, maxChars)));

  const JUNK_IMAGE_URL_PATTERN =
    /(?:^|[/_.-])(?:vip[-_]?0?\d*|qrcode|qr[-_]?code|avatar|logo|icon|emoji|banner|advert|loading|spinner|placeholder|badge|arrow|close|btn|star|collect|kefu|meiqia|mini[-_]?program)(?:[/_.-]|$)/i;

  const isJunkImageUrl = (urlStr) => {
    const norm = normalizeMediaUrl(urlStr);
    return !norm || /\.(?:svg|ico)(\?|#|$)/i.test(norm) || JUNK_IMAGE_URL_PATTERN.test(norm);
  };

  function isJunkImageElement(img) {
    if (!img || isHiddenOrClutter(img)) return true;
    const src = getElSrc(img);
    const alt = String(img.getAttribute?.("alt") || img.alt || "");
    if (!src || isJunkImageUrl(src) || /vip|会员|二维码|下载\s*app|扫码|头像|logo|icon/i.test(alt)) return true;
    const nw = Number(img.naturalWidth || 0);
    const nh = Number(img.naturalHeight || 0);
    return nw > 0 && nh > 0 && nw < 48 && nh < 48;
  }

  const CONTENT_IMG_ATTR_RES = ["data-(?:src|original|lazy-src)", "src"].map(
    (a) => new RegExp(`(?:[\\s/\\x22\\x27])${a}\\s*=\\s*(?:\\x22([^\\x22]+)\\x22|\\x27([^\\x27]+)\\x27|((?:[^\\s\\x22\\x27\`<>/]|/(?!>))+))`, "i")
  );
  const addValidImageUrl = (col, raw) => {
    const n = normalizeMediaUrl(raw);
    if (!n || isJunkImageUrl(n)) return false;
    col.add(n);
    return true;
  };

  function extractContentImageUrlsFromHtml(htmlStr) {
    if (typeof htmlStr !== "string" || !htmlStr) return [];
    const col = makeUniqueCollector(0);
    RE_IMG_TAG.lastIndex = 0;
    for (let m; (m = RE_IMG_TAG.exec(htmlStr)) !== null; ) {
      if (RE_IMG_ALT_JUNK.test(m[0])) continue;
      for (const re of CONTENT_IMG_ATTR_RES) {
        const match = re.exec(m[0]);
        if (match && addValidImageUrl(col, String(match[1] || match[2] || match[3] || "").replace(RE_AMP_ENT, "&"))) break;
      }
    }
    return col.items;
  }

  const MEDIA_WALK_NESTED_KEYS = [
    "data", "pageProps", "listeningInfos", "questionInfos", "question",
    "questionInfo", "material", "parts", "sectionList", "questionList", "materials", "children",
  ];

  function walkMediaTree(rootObj, maxDepth, arrayCap, nestedKeys, onObject) {
    const visited = new Set();
    (function walk(node, depth) {
      if (!isObj(node) || depth > maxDepth || visited.has(node)) return;
      visited.add(node);
      if (Array.isArray(node)) {
        for (let i = 0, cap = Math.min(node.length, arrayCap); i < cap; i += 1) walk(node[i], depth + 1);
        return;
      }
      onObject(node, walk, depth);
      for (const key of nestedKeys) if (isObj(node[key])) walk(node[key], depth + 1);
    })(rootObj, 0);
  }

  function collectContentImageUrlsFromObject(rootObj) {
    const col = makeUniqueCollector(30);
    const addUrl = (raw) => addValidImageUrl(col, raw);
    const directKeys = ["imageUrl", "image_url", "imgUrl", "img_url", "picUrl", "pic_url", "pictureUrl", "diagramUrl", "chartUrl"];
    const htmlKeys = ["stem", "content", "questionStem", "topic", "prompt", "description", "describe", "materialStem"];
    walkMediaTree(rootObj, 7, 60, MEDIA_WALK_NESTED_KEYS, (node) => {
      for (const k of directKeys) if (typeof node[k] === "string") addUrl(node[k]);
      for (const k of htmlKeys) {
        if (typeof node[k] === "string" && RE_IMG_TAG_HINT.test(node[k])) extractContentImageUrlsFromHtml(node[k]).forEach(addUrl);
      }
    });
    return col.items;
  }

  function recordObservedAudioUrl(rawUrl) {
    const norm = normalizeMediaUrl(rawUrl);
    if (!norm || isExcludedSpeakingAudioUrl(norm)) return;
    const href = safeHref();
    const key = canonicalPageIdentity(href) || "__global__";
    let list = observedMediaByPassage.get(key);
    if (!list) {
      observedMediaByPassage.set(key, (list = []));
      capCollectionSize(observedMediaByPassage, MAX_PINNED_PASSAGES);
    }
    if (!list.includes(norm)) {
      list.push(norm);
      if (list.length > MAX_OBSERVED_MEDIA_URLS) list.shift();
    }
    if (isActivePracticeMediaRoute(href)) emitDiscoveredMedia([{ url: norm, kind: "audio" }]);
  }

  const getActiveMediaHandler = (href) =>
    isActivePracticeMediaRoute(href) ? getMessageHandler("ieltsWorkbenchMediaDiscovered") : null;

  function emitDiscoveredMedia(items) {
    const href = safeHref();
    const handler = items?.length ? getActiveMediaHandler(href) : null;
    if (!handler) return;
    const fresh = [];
    for (const item of items) {
      const kind = item?.kind === "audio" ? "audio" : "image";
      const norm = typeof item?.url === "string" ? normalizeMediaUrl(item.url) : "";
      const dedupKey = `${kind}:${norm}`;
      if (!norm || (kind === "image" && isJunkImageUrl(norm)) || (kind === "audio" && isExcludedSpeakingAudioUrl(norm)) || reportedMediaUrls.has(dedupKey)) continue;
      reportedMediaUrls.add(dedupKey);
      capCollectionSize(reportedMediaUrls, MAX_REPORTED_MEDIA_URLS);
      fresh.push({ url: norm, kind });
    }
    if (!fresh.length) return;
    const msg = { type: "media_discovered", source_url: href, urls: fresh };
    try { handler.postMessage(JSON.stringify(msg)); }
    catch (_) { tryRun(() => handler.postMessage(msg), undefined, "ipc_media_discovered"); }
  }

  function createMediaCollector(isSpeakRoute) {
    const items = [];
    const addAudio = (raw, forceSpeak) => {
      const u = normalizeMediaUrl(raw);
      if (u && (!(isSpeakRoute || forceSpeak) || !isExcludedSpeakingAudioUrl(u))) items.push({ url: u, kind: "audio" });
    };
    const addImage = (raw) => { if (!isSpeakRoute && raw) items.push({ url: raw, kind: "image" }); };
    return {
      addAudio, addImage,
      addFromObj(obj) {
        collectAudioUrlsFromObject(obj).forEach((u) => addAudio(u));
        if (!isSpeakRoute) collectContentImageUrlsFromObject(obj).forEach(addImage);
      },
      flush() { if (items.length) emitDiscoveredMedia(items); },
    };
  }

  function discoverAndReportMediaFromNetworkBody(rawUrl, body, precomputedMeta, reqBodyParsed, requestPassageKey) {
    const href = safeHref();
    if (!isObj(body) || !isActivePracticeMediaRoute(href)) return;
    const u = lower(rawUrl);
    const spk = extractSpeakingRecordings(rawUrl, reqBodyParsed, body);
    if (!isQuestionEndpointUrl(u, true) && !isObjectiveResultUrl(u) && !isWritingReadUrl(u, false) && !spk) return;
    const ctx = buildCurrentRouteContext(href);
    if (!ctx || ctx.isCatalog) return;
    if (ctx.isSpeakPart23 && ctx.key && requestPassageKey && passageKeysConflict(ctx.key, requestPassageKey)) return;
    const meta = precomputedMeta !== undefined ? precomputedMeta : extractNetworkEntryMetadata(rawUrl, body);
    if (meta && metaConflictsWithCurrentRoute(meta, ctx)) return;
    const entryEntityId = meta?.entityId || extractPrimaryRouteId(rawUrl) || "";
    const entryResultId = meta?.resultId || extractRouteResultId(rawUrl) || "";
    if ((!ctx.isSpeakPart23 && ctx.entityId && entryEntityId && entryEntityId !== ctx.entityId) ||
      (ctx.resultId && entryResultId && !routeMatchesResultId(entryResultId, ctx))) return;
    const col = createMediaCollector(ctx.isSpeakRoute);
    if (spk) spk.items.forEach((it) => col.addAudio(it.url, true));
    else col.addFromObj(body);
    col.flush();
  }

  function discoverAndReportMediaFromDOM() {
    const href = safeHref();
    if (!getActiveMediaHandler(href)) return;
    const isSpeakRoute = isSpeakingRoute(href);
    const col = createMediaCollector(isSpeakRoute);
    extractObservedAudioUrls().forEach((u) => col.addAudio(u));
    const nextQ = extractCurrentNextDataQuestion();
    if (nextQ) col.addFromObj(nextQ);
    for (const item of asArr(extractCurrentNextDataSpeakingList())) {
      asArr(item?.question?.listenUrl).forEach((raw) => col.addAudio(raw, true));
    }
    if (!isSpeakRoute) {
      const sel = ['[class*="stem"]', '[class*="question"]', '[class*="passage"]', ".writing-prompt", '[class*="material"]']
        .map((p) => `${p} img[src]`).join(", ");
      for (const img of safeQueryAll(sel)) if (!isJunkImageElement(img)) col.addImage(getElSrc(img));
    }
    col.flush();
  }

  function discoverAndReportMediaFromCachedEntries() {
    const href = safeHref();
    const ctx = getActiveMediaHandler(href) ? buildCurrentRouteContext(href) : null;
    if (!ctx || ctx.isCatalog) return;
    const seenSeq = new Set();
    const reportEntry = (entry, meta) => {
      if (!entry?.body || seenSeq.has(entry.__seq)) return;
      seenSeq.add(entry.__seq);
      discoverAndReportMediaFromNetworkBody(entry.url, entry.body, meta, entry.request_body, entry.__requestPassageKey);
    };
    forEachRoutePinnedEntry(ctx, (entry, meta) => { reportEntry(entry, meta); }, { checkPart23: true, includeResultId2: true });
    for (const entry of networkCache) {
      if (!entry?.body || seenSeq.has(entry.__seq)) continue;
      const keyHit = ctx.key && (entry.__passageKey === ctx.key || entry.__requestPassageKey === ctx.key);
      if (!keyHit && !entryMatchesCtxIds(entry, ctx, true)) continue;
      const meta = getEntryMeta(entry);
      if (!meta || !metaConflictsWithCurrentRoute(meta, ctx)) reportEntry(entry, meta);
    }
  }

  function installPassiveMediaObservers() {
    const recordDomAudio = (node, src) => {
      if (typeof src !== "string" || !src || RE_VIDEO_EXT.test(src)) return;
      const href = safeHref();
      if (!isSpeakingRoute(href) || (!isExcludedSpeakingAudioUrl(src) && isSpeakingAllowedDomAudioNode(node, href))) {
        recordObservedAudioUrl(src);
      }
    };
    tryRun(() => {
      const mp = typeof HTMLMediaElement !== "undefined" ? HTMLMediaElement?.prototype : null;
      if (typeof mp?.play === "function" && !mp.play.__ieltsWbWrapped) {
        const origPlay = mp.play;
        const wrappedMediaPlay = function wrappedMediaPlay() {
          tryRun(() => recordDomAudio(this, this.currentSrc || this.src || ""), undefined, "media_observer_capture");
          tryRun(() => { if (!this?.isConnected) attachActivityAudioInstanceListeners(this); }, undefined, "activity_audio_bind");
          return origPlay.apply(this, arguments);
        };
        wrappedMediaPlay.__ieltsWbWrapped = true;
        mp.play = wrappedMediaPlay;
      }
      const srcDesc = mp ? Object.getOwnPropertyDescriptor(mp, "src") : null;
      if (typeof srcDesc?.set === "function" && srcDesc.configurable && !srcDesc.set.__ieltsWbWrapped) {
        const wrappedSet = function wrappedMediaSrcSet(val) {
          tryRun(() => recordDomAudio(this, val), undefined, "media_observer_capture");
          return srcDesc.set.call(this, val);
        };
        wrappedSet.__ieltsWbWrapped = true;
        Object.defineProperty(mp, "src", {
          configurable: true, enumerable: srcDesc.enumerable, get: srcDesc.get, set: wrappedSet,
        });
      }
      if (typeof window.Audio === "function" && !window.Audio.__ieltsWbWrapped) {
        const OrigAudio = window.Audio;
        const WrappedAudio = function Audio(src) {
          tryRun(
            () => { if (typeof src === "string" && src && !isSpeakingRoute(safeHref())) recordObservedAudioUrl(src); },
            undefined,
            "media_observer_capture"
          );
          const inst = arguments.length === 0 || src === undefined ? new OrigAudio() : new OrigAudio(src);
          tryRun(() => attachActivityAudioInstanceListeners(inst), undefined, "activity_audio_bind");
          return inst;
        };
        WrappedAudio.__ieltsWbWrapped = true;
        WrappedAudio.prototype = OrigAudio.prototype;
        tryRun(() => Object.setPrototypeOf(WrappedAudio, OrigAudio));
        window.Audio = WrappedAudio;
      }
    }, undefined, "media_observer_install");
  }

  const isRealDomElement = (el) => tryRun(() => typeof Element !== "undefined" && el instanceof Element, false);

  function extractInnerClassText(el, className) {
    if (!el) return "";
    if (isRealDomElement(el) && typeof el.querySelector === "function") {
      const found = tryRun(() => {
        const child = el.querySelector(`.${className}`);
        return child ? elementText(child) : "";
      }, null, "dom_question_field");
      if (found !== null) return found;
    }
    return tryRun(() => {
      let re = innerClassRegexCache.get(className);
      if (!re) {
        const esc = className.replace(RE_ESCAPED_REGEX, "\\$&");
        re = new RegExp(`<([a-z0-9]+)[^>]*class=["'][^"']*\\b${esc}\\b[^"']*["'][^>]*>([\\s\\S]*?)<\\/[a-z0-9]+>`, "i");
        touchLru(innerClassRegexCache, className, re, 32);
      }
      const m = String(el.innerHTML || "").match(re);
      return m ? cleanText(m[2].replace(RE_HTML_TAG, " ")) : "";
    }, "", "dom_question_field");
  }

  const SKILL_SPECS = [
    ["listen", "listening", "listen", "_tl_", /\blisten(?:ing)?\b/, /listening|听力/],
    ["read", "reading", "read", "_yd_", /\bread(?:ing)?\b/, /reading|阅读/],
    ["write", "writing", "writ", "_xz_", /\bwrit(?:e|ing)\b/, /writing|写作|作文|\btask\s*[12]\b/],
    ["speak", "speaking", "speak", "_ky_", /\bspeak(?:ing)?\b/, /speaking|口语/],
  ];
  const isValidEntity = (tok) => Boolean(tok && !NON_ENTITY_ROUTE_SLUGS.has(tok));
  const pickUniqueSkill = (pred) => {
    const m = SKILL_SPECS.filter(pred);
    return m.length === 1 ? m[0][1] : "";
  };

  function inferSkillHint(sourceUrl, pageTitle, headings) {
    const parsed = resolveUrl(sourceUrl);
    if (parsed) {
      const sec = lower(tryRun(() => parsed.searchParams.get("section"), ""));
      const secMatch = SKILL_SPECS.find(([, , cKey]) => sec.includes(cKey));
      if (secMatch) return secMatch[1];
      const ps = lower(`${parsed.pathname || ""}${parsed.search || ""}`);
      const fromUrl = pickUniqueSkill(([, , , , urlRe]) => urlRe.test(ps));
      if (fromUrl) return fromUrl;
    }
    const validSkills = new Set(SKILL_SPECS.map((s) => s[1]));
    for (const node of safeQueryAll(".score-summary, [data-skill]")) {
      const attr = lower(tryRun(() => node.dataset?.skill || node.getAttribute?.("data-skill"), ""));
      if (validSkills.has(attr)) return attr;
    }
    const combined = lower(`${pageTitle || ""} ${asArr(headings).join(" ")}`);
    return pickUniqueSkill(([, , , , , txtRe]) => txtRe.test(combined)) || "unknown";
  }

  function extractQuestionRows() {
    const rows = [], seen = new Set();
    const parseIntMatch = (raw, re = /\d+/) => { const m = String(raw || "").match(re); return m ? parseInt(m[m.length - 1], 10) : 0; };
    const dataAttr = (el, k) => el.dataset?.[k] || el.getAttribute?.(`data-${k}`) || "";
    const readAns = (root, sel) => {
      const node = root?.querySelector?.(sel);
      return node ? cleanText(elementText(node)).replace(RE_ANS_CN_PREFIX, "").replace(RE_ANS_EN_PREFIX, "").trim() : "";
    };
    const pushRow = (q_num, user_answer, correct_answer, part = 0, question_text = "", transcript_excerpt = "") => {
      seen.add(q_num); rows.push({ q_num, part, question_text, user_answer, correct_answer, transcript_excerpt });
    };
    safeQueryAll(".question-item").forEach((el, i) => tryRun(() => {
      const qNum = parseIntMatch(dataAttr(el, "qnum") || extractInnerClassText(el, "q-num")) || (i + 1);
      if (seen.has(qNum)) return;
      const partNum = parseInt(dataAttr(el, "part"), 10);
      pushRow(qNum, extractInnerClassText(el, "user-answer"), extractInnerClassText(el, "correct-answer"),
        Number.isFinite(partNum) && partNum > 0 ? partNum : 0, extractInnerClassText(el, "question-text"), extractInnerClassText(el, "transcript-excerpt"));
    }, undefined, "dom_question_rows"));
    const ansSel = clsSel(["right-answer", "correct", "standard"]);
    for (const input of safeQueryAll('.analysis-click-wrapper input[id^="titleNum"], input[id^="titleNum"]')) {
      tryRun(() => {
        const qNum = parseIntMatch(input.id, /titleNum(\d+)/i);
        if (!qNum || seen.has(qNum)) return;
        const wrap = isRealDomElement(input) ? input.closest?.('.analysis-click-wrapper, [class*="answer-con"]') : null;
        pushRow(qNum, cleanText(input.value || input.getAttribute?.("value") || ""), readAns(wrap, ansSel));
      }, undefined, "dom_question_rows");
    }
    const checkedSel = 'input[type="radio"]:checked, input[type="checkbox"]:checked, [class*="checked"], [class*="selected"]';
    const wrapAnsSel = clsSel(["right-answer", "correct-answer", "standard"]);
    for (const wrap of safeQueryAll('[class*="question-wrap"][data-qnum], [class*="choice-item"][data-qnum]')) {
      if (isHiddenOrClutter(wrap)) continue;
      tryRun(() => {
        const qNum = parseIntMatch(dataAttr(wrap, "qnum"));
        if (!qNum || seen.has(qNum)) return;
        const checked = wrap.querySelector?.(checkedSel);
        const userAns = checked ? cleanText(checked.value || checked.getAttribute?.("data-option") || checked.getAttribute?.("value") || elementText(checked)) : "";
        const correctAns = readAns(wrap, wrapAnsSel);
        if (userAns || correctAns) pushRow(qNum, userAns, correctAns);
      }, undefined, "dom_question_rows");
    }
    return rows;
  }

  function extractWritingDom() {
    return tryRun(() => {
      const images = makeUniqueCollector(0), addChart = (raw) => addValidImageUrl(images, raw);
      const promptNode = firstVisible(['[class*="stem-question"]', '[class*="write"] [class*="stem"]', ".writing-prompt"]);
      const promptText = promptNode ? extractWritingBlockText(promptNode) : "";
      if (promptNode) {
        if (isRealDomElement(promptNode) && typeof promptNode.querySelectorAll === "function") {
          for (const img of promptNode.querySelectorAll("img[src]")) if (!isJunkImageElement(img)) addChart(getElSrc(img));
        } else extractContentImageUrlsFromHtml(strVal(promptNode.innerHTML)).forEach(addChart);
      }
      const ta = firstVisible(['[class*="user-answer-card"] textarea', "textarea"]);
      let essayText = ta ? normalizeWritingParagraphText(typeof ta.value === "string" ? ta.value : extractWritingBlockText(ta)) : "";
      if (!essayText) {
        const ps = safeQueryAll('[class*="my-answer-warp"] [class*="text-box"] p, [class*="answer"] [class*="text-box"] p').filter((p) => !isHiddenOrClutter(p));
        essayText = ps.map(extractWritingBlockText).filter(Boolean).join("\n\n") ||
          extractWritingBlockText(firstVisible(['[class*="my-answer-warp"] [class*="text-box"], [class*="answer"] [class*="text-box"]']));
      }
      const countNode = firstVisible(['[class*="my-answer-title-left"] [class*="count"] i']);
      const footerNode = !countNode ? firstVisible(['[class*="user-answer-footer"]']) : null;
      const countNum = countNode ? parseInt(elementText(countNode).replace(/[^\d]/g, ""), 10) : 0;
      const footerMatch = footerNode?.textContent ? elementText(footerNode).match(/(?:word\s*count|字数)\s*[:：]?\s*(\d+)/i) : null;
      const wordCount = Number.isFinite(countNum) && countNum > 0 ? countNum : footerMatch ? parseInt(footerMatch[1], 10) : essayText ? essayText.split(RE_WS).filter(Boolean).length : 0;
      const timeText = cleanText(elementText(firstVisible(['[class*="my-answer-title-left"] [class*="use-time"] i', clsSel(["style_time__", "timer", "use-time"])])));
      const colon = timeText.match(/(\d+):(\d{1,2})(?::(\d{1,2}))?/), minM = !colon && timeText.match(/(\d+)\s*(?:min|分钟|分)/i), secM = !colon && !minM && timeText.match(/(\d+)\s*(?:sec|s|秒)/i);
      const durationSec = colon ? (colon[3] !== undefined ? +colon[1] * 3600 + +colon[2] * 60 + +colon[3] : +colon[1] * 60 + +colon[2]) : minM ? parseInt(minM[1], 10) * 60 : secM ? parseInt(secM[1], 10) : 0;
      const imageUrl = images.items[0] || "";
      return !promptText && !essayText && !imageUrl ? null : { prompt_text: promptText, image_url: imageUrl, image_urls: images.items, essay_text: essayText, word_count: wordCount, duration_sec: durationSec };
    }, null, "dom_writing");
  }

  const forEachAllowedDomAudioNode = (sel, href, isSpeak, fn) => {
    for (const node of safeQueryAll(sel)) {
      if (!isSpeak || isSpeakingAllowedDomAudioNode(node, href)) tryRun(() => fn(node), undefined, "dom_audio_node");
    }
  };

  function extractSpeakingDom() {
    const href = safeHref();
    if (!isSpeakingRoute(href)) return null;
    const stems = makeUniqueCollector(24);
    const promptAudio = makeUniqueCollector(24);
    const recordedAudio = makeUniqueCollector(24);
    tryRun(() => {
      for (const node of safeQueryAll(clsSel(["style_stem__", "style_stem-question__"]))) {
        if (stems.items.length >= 24) break;
        const txt = isHiddenOrClutter(node) ? "" : extractWritingBlockText(node);
        if (txt) stems.add(txt, txt.slice(0, 4000));
      }
      forEachAllowedDomAudioNode("audio[src], audio source[src], [data-audio-url]", href, true, (node) => {
        const norm = normalizeMediaUrl(node.getAttribute?.("src") || node.getAttribute?.("data-audio-url") || strVal(node.src));
        if (!norm || isExcludedSpeakingAudioUrl(norm)) return;
        if (hasAncestorMatchingClass(node, RE_SPEAK_RECORDED_CLS)) recordedAudio.add(norm);
        else if (hasAncestorMatchingClass(node, RE_SPEAK_PROMPT_CLS)) promptAudio.add(norm);
      });
    }, undefined, "dom_speaking");
    return !stems.items.length && !promptAudio.items.length && !recordedAudio.items.length ? null
      : { stems: stems.items, prompt_audio_urls: promptAudio.items, recorded_audio_urls: recordedAudio.items };
  }

  function extractDom() {
    const d = doc(), pageTitle = cleanText(d?.title || "");
    const headings = Array.from(new Set(safeQueryAll("h1, h2, h3").map((n) => elementText(n)).filter(Boolean))).slice(0, 20);
    const transcriptCol = makeUniqueCollector(10);
    const rawTNodes = safeQueryAll(clsSel(["lyric-wrap", "lyric-wrap-read", "transcript"])).filter((n) => !isHiddenOrClutter(n));
    let leafTNodes = rawTNodes;
    if (rawTNodes.length > 1) {
      if (rawTNodes.some((n) => n?.parentElement != null)) {
        const tNodeSet = new Set(rawTNodes), containers = new Set();
        for (const n of rawTNodes) for (let cur = n?.parentElement, dep = 0; cur && dep < 64; dep += 1, cur = cur.parentElement) if (tNodeSet.has(cur)) containers.add(cur);
        leafTNodes = rawTNodes.filter((n) => !containers.has(n));
      } else {
        const nodeContains = (p, c) => typeof p.contains === "function" && tryRun(() => p.contains(c), false);
        leafTNodes = rawTNodes.filter((n) => !rawTNodes.some((o) => o !== n && nodeContains(n, o)));
      }
    }
    for (const node of leafTNodes) {
      if (transcriptCol.items.length >= 10) break;
      const txt = extractRichBlockText(stripHiddenAndClutterFromClone(node) || node, false);
      if (txt) transcriptCol.add(txt, txt.slice(0, 60000));
    }
    const nextDataQuestion = extractCurrentNextDataQuestion(), nextDataSpeakingList = extractCurrentNextDataSpeakingList();
    const firstSpk = asArr(nextDataSpeakingList)[0] || null;
    const resolvedDomTitle = inferSourceTestName(pageTitle, headings, nextDataQuestion || firstSpk) || (() => {
      const bannerTitle = elementText(safeQueryFirst('[class*="Result_banner-title__"]')), paperTitle = elementText(safeQueryFirst(".paper-title"));
      const areaTitle = elementText(safeQueryFirst('[class*="style_content-area__"] [class*="style_title__"] [class*="style_text1__"]'));
      return cleanSourceTestTitle(nextDataQuestion?.ieltsName || nextDataQuestion?.questionName || firstSpk?.ieltsName || firstSpk?.questionName || bannerTitle || paperTitle || areaTitle || headings[0] || pageTitle) || bannerTitle || paperTitle || headings[0] || pageTitle;
    })();
    const mainEl = tryRun(() => safeQueryFirst("main") || d?.body || null, null, "dom_main_el"), nd = readRawNextData();
    return {
      title: resolvedDomTitle, headings,
      breadcrumbs: safeQueryAll('[class*="breadcrumb"]').map((n) => elementText(n)).filter(Boolean).slice(0, 5),
      score_summary: [".score-summary", '[class*="Result_banner-box__"]', '[class*="Result_banner__"]'].map((s) => elementText(safeQueryFirst(s))).find(Boolean) || "",
      text_excerpt: mainEl ? tryRun(() => elementText(mainEl, MAX_TEXT_EXCERPT_CHARS + 256).slice(0, MAX_TEXT_EXCERPT_CHARS), "", "dom_text_excerpt") : "",
      question_rows: extractQuestionRows(), transcripts: transcriptCol.items, observed_audio_urls: extractObservedAudioUrls(),
      writing: extractWritingDom(), speaking: extractSpeakingDom(),
      next_data_hint: isObj(nd) ? { page: String(nd.page || ""), query: isObj(nd.query) ? nd.query : {} } : null,
      next_data_question: nextDataQuestion, next_data_speaking_list: nextDataSpeakingList,
      iframe_count: tryRun(() => d?.getElementsByTagName?.("iframe")?.length || 0, 0, "dom_iframe_count"),
      has_shadow_roots: tryRun(() => Boolean(d && [d.body, safeQueryFirst("#__next"), safeQueryFirst("main"), safeQueryFirst('[class*="result"]')].some((el) => el?.shadowRoot)), false, "dom_shadow_roots"),
    };
  }

  const normalizeWritingParagraphText = (raw) => normalizeBlockPreservingNewlines(raw).replace(RE_MULTI_NL, "\n\n");
  const HTML_ENTITY_MAP = {
    nbsp: " ", hellip: "...", mdash: "—", ndash: "–", rsquo: "’", lsquo: "‘",
    rdquo: "”", ldquo: "“", lt: "<", gt: ">", quot: '"', apos: "'",
  };
  const decodeNumericEntity = (radix) => (_, num) => {
    const code = parseInt(num, radix);
    return Number.isFinite(code) && code > 0 && code <= 0x10ffff ? String.fromCodePoint(code) : "";
  };
  const decodeDecEntity = decodeNumericEntity(10);
  const decodeHexEntity = decodeNumericEntity(16);
  function decodeWritingHtmlEntities(str) {
    const s = String(str || "");
    if (!s.includes("&")) return s;
    return s
      .replace(RE_ENTITY_NAMED, (_, k) => HTML_ENTITY_MAP[k.toLowerCase()])
      .replace(/&#39;/g, "'").replace(RE_ENTITY_DEC, decodeDecEntity).replace(RE_ENTITY_HEX, decodeHexEntity).replace(RE_AMP_ENT, "&");
  }

  const VOID_HTML_TAGS = new Set([
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
  ]);

  function stripHiddenAndClutterElementsFromHtml(html) {
    const src = String(html || "").replace(RE_SCRIPT_STYLE_BLOCK, "");
    if (!src.includes("data-ielts-wb-clutter") && !src.includes("aria-hidden") && !src.includes("hidden")) return src;
    const hasHiddenAttr = (attrsRaw) => {
      if (!attrsRaw) return false;
      RE_HTML_ATTR.lastIndex = 0;
      for (let m; (m = RE_HTML_ATTR.exec(attrsRaw)) !== null; ) {
        const name = lower(m[1]), val = m[2] ?? m[3] ?? m[4] ?? null;
        if ((name === "data-ielts-wb-clutter" && val === "1") || (name === "aria-hidden" && lower(val) === "true") ||
          (name === "hidden" && (val === null || /^(?:|hidden|true)$/i.test(String(val))))) return true;
      }
      return false;
    };
    let out = "", lastIdx = 0, skipTag = "", skipDepth = 0;
    RE_HTML_OPEN_CLOSE_TAG.lastIndex = 0;
    for (let m; (m = RE_HTML_OPEN_CLOSE_TAG.exec(src)) !== null; ) {
      const isClose = m[1] === "/", tag = lower(m[2]), rawAttrs = m[3] || "";
      const isSelfClosing = !isClose && /\/\s*$/.test(rawAttrs) && !/=\s*[^\s\x22\x27]*\/\s*$/.test(rawAttrs);
      const isVoid = isSelfClosing || VOID_HTML_TAGS.has(tag);
      if (skipTag) {
        if (tag === skipTag && !isVoid && (skipDepth += isClose ? -1 : 1) <= 0) { skipTag = ""; skipDepth = 0; lastIdx = RE_HTML_OPEN_CLOSE_TAG.lastIndex; }
        continue;
      }
      if (!isClose && hasHiddenAttr(isSelfClosing ? rawAttrs.replace(/\/\s*$/, "") : rawAttrs)) {
        out += src.slice(lastIdx, m.index);
        if (isVoid) lastIdx = RE_HTML_OPEN_CLOSE_TAG.lastIndex;
        else { skipTag = tag; skipDepth = 1; }
      }
    }
    return skipTag ? out : out + src.slice(lastIdx);
  }

  function htmlToNormalizedText(html, paragraphMode) {
    const decoded = decodeWritingHtmlEntities(
      stripHiddenAndClutterElementsFromHtml(html)
        .replace(RE_BR_TAG, "\n").replace(paragraphMode ? RE_CLOSE_BLOCK_PARA : RE_CLOSE_BLOCK_LINE, paragraphMode ? "\n\n" : "\n")
        .replace(RE_INLINE_FMT_TAG, "").replace(RE_HTML_TAG, " ")
    );
    return paragraphMode ? normalizeWritingParagraphText(decoded) : normalizeBlockPreservingNewlines(decoded);
  }

  function extractRichBlockText(el, paragraphMode) {
    if (!el || isHiddenOrClutter(el)) return "";
    return tryRun(() => {
      const target = paragraphMode ? stripHiddenAndClutterFromClone(el) || el : el;
      const html = strVal(target.innerHTML);
      const isRich = paragraphMode ? RE_RICH_PARA_HINT.test(html) || html.includes("\n") || html.includes("\r") : RE_RICH_LINE_HINT.test(html);
      if (html && isRich) return htmlToNormalizedText(html, paragraphMode);
      return paragraphMode ? normalizeWritingParagraphText(fastText(target)) : normalizeBlockPreservingNewlines(fastText(target));
    }, paragraphMode ? normalizeWritingParagraphText(fastText(el)) : elementText(el), "dom_rich_text");
  }
  const extractWritingBlockText = (el) => extractRichBlockText(el, true);

  const stripHtmlOrDecodeEntities = (raw) => {
    const t = String(raw || "");
    return t && /<[a-z]/i.test(t) ? htmlToNormalizedText(t, true) : t && t.includes("&") ? decodeWritingHtmlEntities(t) : t;
  };
  const normalizeWritingEssayForFingerprint = (raw) => normalizeAnswerToken(stripHtmlOrDecodeEntities(raw));

  function normalizeMediaUrl(raw) {
    if (typeof raw !== "string") return "";
    const trimmed = raw.trim();
    if (!trimmed || /^(?:data:|blob:|javascript:|#)/i.test(trimmed)) return "";
    const parsed = resolveUrl(trimmed.startsWith("//") ? `https:${trimmed}` : trimmed);
    return parsed && (parsed.protocol === "https:" || parsed.protocol === "http:") ? parsed.href : "";
  }

  const isMediaAudioUrl = (urlStr) => RE_AUDIO_EXT.test(String(urlStr || ""));

  function extractObservedAudioUrls() {
    const col = makeUniqueCollector(30);
    const href = safeHref();
    const isSpeakRoute = isSpeakingRoute(href);
    const addCandidate = (raw) => {
      const norm = normalizeMediaUrl(raw);
      if (norm && !(isSpeakRoute && isExcludedSpeakingAudioUrl(norm))) col.add(norm);
    };
    forEachAllowedDomAudioNode("audio[src], source[src], [data-audio-url]", href, isSpeakRoute, (node) => {
      const src = getElSrc(node);
      const isLooseSource = upperTag(node) === "SOURCE" && upperTag(node.parentElement) !== "AUDIO";
      if (!isLooseSource || (src && (lower(node.getAttribute?.("type") || node.type).startsWith("audio/") || isMediaAudioUrl(src)))) {
        addCandidate(src);
      }
      if (!isLooseSource) addCandidate(node.getAttribute?.("data-audio-url") || node.dataset?.audioUrl || "");
    });
    tryRun(
      () => (observedMediaByPassage.get(canonicalPageIdentity(href) || "__global__") || []).forEach(addCandidate),
      undefined,
      "dom_observed_audio"
    );
    if (!isSpeakRoute) {
      tryRun(() => {
        for (const entry of (typeof performance !== "undefined" ? performance?.getEntriesByType?.("resource") : null) || []) {
          if (typeof entry?.name !== "string") continue;
          if (passageEnteredPerfTime > 0 && typeof entry.startTime === "number" && entry.startTime < passageEnteredPerfTime) continue;
          const initType = lower(entry.initiatorType);
          const isNonAudio = RE_NON_AUDIO_EXT.test(entry.name);
          if (initType === "audio" || (initType === "media" && !isNonAudio) || isMediaAudioUrl(entry.name)) addCandidate(entry.name);
        }
      }, undefined, "dom_perf_audio");
    }
    return col.items;
  }

  function fnv1aHex(input) {
    const str = String(input || "");
    let h1 = 0x811c9dc5;
    let h2 = 0x01000193;
    for (let i = 0; i < str.length; i += 1) {
      const c = str.charCodeAt(i);
      h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
      h2 = Math.imul(h2 ^ ((c + i) & 0xffff), 0x85ebca6b) >>> 0;
    }
    return (h1 >>> 0).toString(16).padStart(8, "0") + (h2 >>> 0).toString(16).padStart(8, "0");
  }

  function extractIdFromObject(obj, keys) {
    if (!isObj(obj)) return "";
    for (const target of isObj(obj.data) ? [obj, Array.isArray(obj.data) ? obj.data[0] : obj.data] : [obj]) {
      if (!isObj(target)) continue;
      for (const k of keys) if (target[k] != null && String(target[k]).trim() !== "") return String(target[k]).trim();
    }
    return "";
  }

  function normalizeWritingTaskToken(raw) {
    const text = lower(cleanText(raw));
    if (!text) return "";
    if (/^(?:1|task\s*1|t1|小作文|writing_task_1)$/.test(text)) return "task1";
    if (/^(?:2|task\s*2|t2|大作文|writing_task_2)$/.test(text)) return "task2";
    const m = text.match(/(?:_t|_task)([12])$/);
    return m ? `task${m[1]}` : "";
  }

  function inferWritingTaskFromText(raw) {
    const text = normalizeWritingSourceCode(raw);
    if (!text) return "";
    const t1 = /\btask\s*1\b|小作文|\b20\s*minutes\b|at\s+least\s+150\s+words/i.test(text);
    const t2 = /\btask\s*2\b|大作文|\b40\s*minutes\b|at\s+least\s+250\s+words/i.test(text);
    return t1 !== t2 ? (t1 ? "task1" : "task2") : "";
  }

  function isMockWritingContext(sourceUrl, routeCtx, entries) {
    const normPath = normPathOf(sourceUrl);
    if (/\/ielts\/(?:mock|newmock|paper)(?:\/|$)|\/analysis\/write(?:\/|$)/.test(normPath)) return true;
    if (routeCtx?.isMockMulti) return true;
    return asArr(entries).some((e) => lower(e?.url).includes("getmockreport"));
  }

  function inferWritingTaskAndFallbackQId(parsedPage, dom, entries) {
    const taskKeys = ["taskType", "task_type", "task"];
    const direct = (parsedPage && normalizeWritingTaskToken(qParamOf(parsedPage, taskKeys))) ||
      (isObj(dom?.writing) && (inferWritingTaskFromText(dom.writing.prompt_text || "") || (dom.writing.image_url ? "task1" : ""))) ||
      (isObj(dom) && inferWritingTaskFromText(`${dom.title || ""} ${asArr(dom.headings).join(" ")}`));
    if (direct) return { taskType: direct, fallbackQId: "" };

    const list = asArr(entries);
    const qIdKeys = ["questionId", "question_id", "questionCode", "serialNumber"];
    let fallbackQId = "";
    for (let i = list.length - 1; i >= 0; i -= 1) {
      const entry = list[i];
      const u = lower(entry?.url);
      if (!u || !(isQuestionEndpointUrl(u, false) || isWritingApiUrl(u))) continue;
      const reqBody = isObj(entry.request_body) ? entry.request_body : null;
      const body = isObj(entry.body) ? entry.body : null;
      const records = isWritingApiUrl(u) && body ? extractWritingRecordsFromBody(body) : [];
      const bestRec = records.length ? selectBestWritingRecord(records) || records[0] : null;
      const data = body
        ? Array.isArray(body.data) && isObj(body.data[0]) ? body.data[body.data.length - 1] : isObj(body.data) ? body.data : body : null;
      const qInfo = data ? (isObj(data.questionInfo) ? data.questionInfo : isObj(data.question) ? data.question : data) : null;
      const entryQId = firstToken(qIdKeys, reqBody, bestRec) || firstToken([...qIdKeys, "id"], qInfo) || firstToken(qIdKeys, data);
      if (fallbackQId && entryQId && entryQId !== fallbackQId) continue;

      const task = (reqBody && (normalizeWritingTaskToken(extractIdFromObject(reqBody, taskKeys)) ||
          normalizeWritingTaskToken(extractIdFromObject(reqBody, ["serialNumber", "questionCode"])) ||
          inferWritingTaskFromText(reqBody.questionName || ""))) ||
        (bestRec && (normalizeWritingTaskToken(extractIdFromObject(bestRec, taskKeys)) ||
          normalizeWritingTaskToken(extractIdFromObject(bestRec, ["serialNumber", "questionCode"])) ||
          inferWritingTaskFromText(`${bestRec.questionName || ""} ${bestRec.ieltsName || ""}`))) ||
        (qInfo && (normalizeWritingTaskToken(
          extractIdFromObject(qInfo, taskKeys) || extractIdFromObject(data, taskKeys) ||
          extractIdFromObject(qInfo, ["serialNumber", "questionCode"])
        ) || inferWritingTaskFromText(`${qInfo.questionName || ""} ${qInfo.ieltsName || ""} ${qInfo.stem || ""}`)));
      if (task) return { taskType: task, fallbackQId };
      if (!fallbackQId && entryQId) fallbackQId = entryQId;
    }
    const urlQId = parsedPage ? normalizeEntityToken(qParamOf(parsedPage, ["questionId", "question_id", "questionCode", "id"])) : "";
    const chosen = (isValidEntity(urlQId) && urlQId) || (isValidEntity(fallbackQId) && fallbackQId) || "";
    return { taskType: "", fallbackQId: chosen };
  }

  function inferWritingTaskType(parsedPage, dom, entries) {
    return inferWritingTaskAndFallbackQId(parsedPage, dom, entries).taskType;
  }

  function inferMockWritingQualifier(parsedPage, dom, entries, isMockWriting) {
    const { taskType, fallbackQId } = inferWritingTaskAndFallbackQId(parsedPage, dom, entries);
    if (isMockWriting) {
      if (taskType) return `mock:${taskType}`;
      if (fallbackQId) return `mock:q:${fallbackQId}`;
      return "mock";
    }
    return taskType || "";
  }

  function findWritingEssayInList(list, opts) {
    for (let i = list.length - 1; i >= 0; i -= 1) {
      const e = list[i];
      const u = lower(e?.url);
      if (!u || opts.skip?.(e)) continue;
      if (!isWritingReadUrl(u, true) && !(opts.formalSubmit ? isWritingSubmitEntry(e, u) : u.includes("saveusernote"))) continue;
      const normRec = (r) => (r ? normalizeWritingEssayForFingerprint(extractEssayTextFromWritingRecord(r)) : "");
      const fromReq = () => (isObj(e.request_body) ? normRec(e.request_body) : "");
      const fromBody = () => (isObj(e.body) ? normRec(selectBestWritingRecord(extractWritingRecordsFromBody(e.body))) : "");
      const essay = opts.reqFirst ? fromReq() || fromBody() : fromBody() || fromReq();
      if (essay) return essay;
    }
    return "";
  }

  function parsePassageKey(key) {
    const p = lower(key).trim().split(":");
    return p.length < 2 || !/^(?:listen|read|write|speak|mock|newmock|paper)$/.test(p[0]) ? null
      : { skill: p[0], kind: p.length === 2 ? "entity" : p[1], id: p.length === 2 ? p[1] : p.slice(2).join(":") };
  }

  function passageKeysConflict(routeKey, entryKey) {
    const rRaw = lower(routeKey).trim();
    const eRaw = lower(entryKey).trim();
    if (!rRaw || !eRaw || rRaw === eRaw) return false;
    const r = parsePassageKey(rRaw);
    const e = parsePassageKey(eRaw);
    if (!r || !e) return false;
    if (!skillsCompatible(r.skill, e.skill)) return true;
    return Boolean(
      r.kind === e.kind &&
      (r.kind === "entity" || r.kind === "result" || r.kind === "report") &&
      r.id && e.id && r.id !== e.id
    );
  }

  function extractObjectiveAnswersDigest(dom, entries) {
    const byNum = new Map();
    const record = (qNum, userAns, correctAns) => {
      const n = Number(qNum);
      if (!Number.isFinite(n) || n <= 0) return;
      const u = normalizeAnswerToken(Array.isArray(userAns) ? userAns.join("/") : userAns);
      const c = normalizeAnswerToken(Array.isArray(correctAns) ? correctAns.join("/") : correctAns);
      const prev = byNum.get(n);
      if (!prev || (!prev.u && u) || (!prev.c && c)) byNum.set(n, { u: u || prev?.u || "", c: c || prev?.c || "" });
    };
    const objListKeys = ["testResultProcessVos", "userResultList", "resultList", "childResults", "results", "list", "items"];
    const absorbList = (arr) => {
      let seq = 0;
      for (const item of asArr(arr)) {
        if (!isPlainObj(item)) continue;
        seq += 1;
        const qn = Number(item.q_num ?? item.qNum ?? item.questionNum ?? item.sortNum ?? item.index ?? seq);
        const ua = item.userAnswer ?? item.user_answer ?? item.studentAnswer ?? item.myAnswer ?? "";
        const ca = item.correctAnswer ?? item.correct_answer ?? item.rightAnswer ?? item.standardAnswer ?? "";
        if (ua !== "" || ca !== "") record(qn, ua, ca);
      }
    };
    for (let i = entries.length - 1; i >= 0; i -= 1) {
      const e = entries[i];
      if (!isObj(e?.body)) continue;
      const u = lower(e.url);
      if (!isObjectiveResultUrl(u) && !u.includes("listtestresult") && !u.includes("/__next_data__/")) continue;
      const data = unwrapDataObj(e.body) || e.body;
      if (Array.isArray(e.body.data)) absorbList(e.body.data);
      else for (const k of objListKeys) if (Array.isArray(data[k]) && data[k].length) { absorbList(data[k]); break; }
      if (byNum.size > 0) break;
    }
    for (const r of asArr(dom?.question_rows)) {
      if (r) record(r.q_num, r.user_answer, r.correct_answer);
    }
    if (!byNum.size) return "";
    return Array.from(byNum.keys()).sort((a, b) => a - b).map((n) => `${n}:${byNum.get(n).u}:${byNum.get(n).c}`).join("|");
  }

  function isNetworkEntryCompatibleWithRoute(entry, skillHint, routeCtx) {
    if (!isObj(entry)) return false;
    if (!routeCtx) return true;
    const skillTag = skillHint && skillHint !== "unknown" ? skillHint : "unknown";
    const routeKey = lower(routeCtx.key || "").trim();
    const reqPKey = lower(entry.__requestPassageKey || entry.request_passage_key || "").trim();
    if (routeCtx.isCatalog) return !reqPKey || !routeKey || reqPKey === routeKey;

    const lowerEntryUrl = lower(entry.url), meta = getEntryMeta(entry), pKey = entryPKey(entry);
    if (skillTag === "writing" || skillTag === "speaking") {
      const shortSeg = skillTag === "writing" ? "write" : "speak";
      if (lowerEntryUrl.includes("gettestresultinfobyresultid") || lowerEntryUrl.includes("listtestresult")) return false;
      if (meta?.skillSeg && meta.skillSeg !== shortSeg && meta.skillSeg !== skillTag && !MOCK_SKILL_SEGS.has(meta.skillSeg)) return false;
      if (pKey && /^(?:listen|read|write|speak):/.test(pKey) && !pKey.startsWith(`${shortSeg}:`)) return false;
      if (reqPKey && /^(?:listen|read|write|speak):/.test(reqPKey) && !reqPKey.startsWith(`${shortSeg}:`)) return false;
    } else if (skillTag === "listening" || skillTag === "reading") {
      const shortSeg = skillTag === "listening" ? "listen" : "read";
      if (meta?.skillSeg && !skillsCompatible(meta.skillSeg, shortSeg)) return false;
      if (pKey && /^(?:listen|read|write|speak):/.test(pKey) && !pKey.startsWith(`${shortSeg}:`)) return false;
      if (reqPKey && /^(?:listen|read|write|speak):/.test(reqPKey) && !reqPKey.startsWith(`${shortSeg}:`)) return false;
    }
    if (meta && metaConflictsWithCurrentRoute(meta, routeCtx)) return false;
    if (routeKey && entryConflictsForPayload(entry, routeKey, routeCtx.isMockMulti, routeCtx.isSpeakPart23)) return false;
    if (routeKey && reqPKey && passageKeysConflict(routeKey, reqPKey)) return false;

    const entryEntityId = normalizeEntityToken(entry.__entityId || entry.entity_id || meta?.entityId || "");
    if (!routeCtx.isMultiEntity && routeCtx.entityId && entryEntityId &&
      entryEntityId !== routeCtx.entityId && !isCrossNsPair(routeCtx.entityId, entryEntityId)) return false;

    const entryResultId = entryRid(entry) || normalizeEntityToken(meta?.resultId || "");
    if (hasConflictingResultId(entryResultId, routeCtx, true)) return false;
    if (routeCtx.isMockMulti && routeCtx.resultId && entryResultId && !routeMatchesResultId(entryResultId, routeCtx) &&
      (isObjectiveResultUrl(lowerEntryUrl) || lowerEntryUrl.includes("listtestresult"))) return false;

    if (typeof entry.__seq === "number" && route.enteredSeq > 0 && entry.__seq <= route.enteredSeq) {
      const epk = lower(entry.__passageKey || entry.passage_key || "").trim();
      const matchesKey = Boolean(routeKey && (epk === routeKey || reqPKey === routeKey));
      const matchesEntity = Boolean(routeCtx.entityId && entryEntityId && entryEntityId === routeCtx.entityId);
      const matchesResult = routeMatchesResultId(entryResultId, routeCtx);
      if (!matchesKey && !matchesEntity && !matchesResult) return false;
    }
    return true;
  }

  function computeSourceFingerprint(sourceUrl, skillHint, dom, cachedResponses) {
    const skillTag = skillHint && skillHint !== "unknown" ? skillHint : "unknown";
    const parsedPage = resolveUrl(sourceUrl), entries = Array.isArray(cachedResponses) ? cachedResponses : networkCache;
    const routeCtx = buildCurrentRouteContext(sourceUrl), { isMockMulti, isSpeakPart23 } = routeCtx;
    const compatibleEntries = entries.filter((entry) => isNetworkEntryCompatibleWithRoute(entry, skillTag, routeCtx));
    const isMockWriting = skillTag === "writing" && isMockWritingContext(sourceUrl, routeCtx, compatibleEntries);
    if (skillTag === "speaking") {
      const isPart23Deterministic = isSpeakPart23 || lower(dom?.next_data_hint?.query?.type) === "part23";
      const scope = isPart23Deterministic ? "part23" : "q";
      const firstSpk = dom?.next_data_speaking_list?.[0];
      const entityId = (isValidEntity(routeCtx.entityId) && routeCtx.entityId) ||
        (isValidEntity(routeCtx.labelId) && routeCtx.labelId) ||
        (firstSpk && normalizeEntityToken(firstSpk.id || firstSpk.parentQuestionCode || firstSpk.serialNumber || "")) ||
        (routeCtx.serialNumber && normalizeEntityToken(routeCtx.serialNumber)) ||
        `h${fnv1aHex(canonicalRouteUrl(sourceUrl || "", { stripSpeakingResultParams: true }))}`;
      return `koolearn:speaking:${scope}:${entityId}`;
    }
    const scopeWriting = (base) => {
      if (skillTag !== "writing") return base;
      const q = inferMockWritingQualifier(parsedPage, dom, compatibleEntries, isMockWriting);
      return q ? `${base}:${q}` : base;
    };
    if (parsedPage) {
      const urlId = qParamOf(parsedPage, ROUTE_RESULT_ID_KEYS);
      if (urlId) return scopeWriting(`koolearn:${skillTag}:result:${urlId}`);
      const reportMatch = String(parsedPage.pathname || "").match(RE_WRITE_PATH_REPORT);
      if (reportMatch?.[1] && isValidEntity(normalizeEntityToken(reportMatch[1]))) return scopeWriting(`koolearn:${skillTag}:report:${reportMatch[1]}`);
      const objPathMatch = String(parsedPage.pathname || "").match(RE_OBJ_PATH_RESULT);
      if (objPathMatch?.[2] && isValidEntity(normalizeEntityToken(objPathMatch[2]))) return `koolearn:${skillTag}:result:${objPathMatch[2]}`;
    }
    const writingFpRe = /(?:saveusernote|getusernotelist|getlastusernote|mywriteanswer|writing\/report|writemodelessay|getmockreport|\/write\/|\/writing\/)/;
    for (let i = compatibleEntries.length - 1; i >= 0; i -= 1) {
      const entry = compatibleEntries[i];
      if (!entry) continue;
      const allowRid = skillTag !== "writing" || isMockMulti || isMockWriting || writingFpRe.test(lower(entry.url));
      const bodyRid = allowRid ? extractIdFromObject(entry.body, RESULT_ID_KEYS) : "";
      if (bodyRid) return scopeWriting(`koolearn:${skillTag}:result:${bodyRid}`);
      const noteId = extractIdFromObject(entry.body, ["writingNoteId", "writing_note_id"]);
      if (noteId) return scopeWriting(`koolearn:${skillTag}:note:${noteId}`);
      const apiId = allowRid ? qParamOf(entry.url, RESULT_ID_KEYS) : "";
      if (apiId) return scopeWriting(`koolearn:${skillTag}:result:${apiId}`);
    }
    const pushLatestFallback = (arr, prefixKey, useReq) => {
      if (compatibleEntries.length > 0) {
        const latest = compatibleEntries[compatibleEntries.length - 1];
        arr.push(prefixKey || canonicalRouteUrl(latest.url || ""));
        tryRun(() => arr.push(JSON.stringify((useReq && latest.request_body) || latest.body || {}).slice(0, 2000)), undefined, "payload_fingerprint");
      } else arr.push(prefixKey || canonicalRouteUrl(sourceUrl || ""));
    };
    if (skillTag === "writing") {
      const canonicalEssay = normalizeWritingEssayForFingerprint(dom?.writing?.essay_text || findWritingEssayInList(compatibleEntries, { reqFirst: true }));
      const writingQKey = isValidEntity(routeCtx?.entityId) ? `q:${routeCtx.entityId}`
        : routeCtx?.serialNumber ? `code:${lower(routeCtx.serialNumber)}`
        : (() => {
            let rawPrompt = dom?.writing?.prompt_text || "";
            for (let i = compatibleEntries.length - 1; !rawPrompt && i >= 0; i -= 1) {
              const b = compatibleEntries[i]?.body;
              if (!isObj(b)) continue;
              const d = unwrapDataObj(b) || (isObj(b.pageProps) ? b.pageProps : b);
              const stem = stemOf(unwrapQuestionInfo(b)) || strVal(d.promptText) || strVal(d.prompt_text);
              if (cleanText(stem)) rawPrompt = stem;
            }
            const p = lower(cleanText(stripHtmlOrDecodeEntities(rawPrompt).trim().replace(RE_TIMING_PREFIX, "")));
            return p ? `prompt:${p.slice(0, 300)}` : lower(cleanSourceTestTitle(dom?.title || ""));
          })();
      const hashParts = [skillTag];
      if (canonicalEssay) hashParts.push(writingQKey, canonicalEssay.slice(0, 2000));
      else pushLatestFallback(hashParts, writingQKey, true);
      return scopeWriting(`koolearn:${skillTag}:hash:${fnv1aHex(hashParts.join("::"))}`);
    }
    const normTitle = lower(cleanSourceTestTitle(dom?.title || "") || cleanText(dom?.title || ""));
    const parts = [skillTag, normTitle], objDigest = extractObjectiveAnswersDigest(dom, compatibleEntries);
    if (objDigest) parts.push(objDigest); else pushLatestFallback(parts, "", false);
    return `koolearn:${skillTag}:hash:${fnv1aHex(parts.join("::"))}`;
  }

  const normalizeBlockPreservingNewlines = (raw) =>
    String(raw || "").replace(RE_CR, "\n").replace(RE_NBSP, " ").replace(RE_HSPACE, " ").replace(RE_NL_PAD, "\n").trim();

  function isAbbreviationPeriod(text, dotIndex) {
    if (dotIndex <= 0 || text[dotIndex] !== ".") return false;
    const prevCh = text.charCodeAt(dotIndex - 1);
    const nextCh = dotIndex + 1 < text.length ? text.charCodeAt(dotIndex + 1) : 0;
    const isDigit = (c) => c >= 48 && c <= 57;
    const isAlnum = (c) => isDigit(c) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
    if ((isDigit(prevCh) && isDigit(nextCh)) || isAlnum(nextCh)) return true;
    const prefix = text.slice(Math.max(0, dotIndex - 24), dotIndex + 1);
    if (RE_ABBREV_MULTI.test(prefix)) return true;
    const m = prefix.match(RE_ABBREV_SINGLE);
    return Boolean(m && SINGLE_WORD_ABBREVIATIONS.has(m[1].toLowerCase()));
  }

  function sentenceBoundaryEndIndex(text, idx) {
    const ch = text[idx];
    if (ch === "\n") return idx;
    if (!RE_SENT_PUNCT.test(ch)) return -1;
    if (ch === "." && ((idx + 1 < text.length && text[idx + 1] === ".") || isAbbreviationPeriod(text, idx))) return -1;
    let endIdx = idx;
    while (endIdx + 1 < text.length && RE_SENT_TRAIL.test(text[endIdx + 1])) endIdx += 1;
    return ch === "。" || ch === "！" || ch === "？" || endIdx + 1 >= text.length || RE_WS_CHAR.test(text[endIdx + 1]) ? endIdx : -1;
  }

  function findAllPositions(haystack, needle) {
    const out = [];
    for (let pos = haystack.indexOf(needle, 0); pos !== -1; pos = haystack.indexOf(needle, pos + 1)) out.push(pos);
    return out;
  }

  const isLatinWordChar = (ch) => {
    if (!ch) return false;
    const c = ch.charCodeAt(0);
    return (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
  };
  const isLatinTokenChar = (t, i) => i >= 0 && i < t.length && (
    isLatinWordChar(t[i]) ||
    ((t[i] === "-" || t[i] === "'" || t[i] === "’") && i > 0 && i + 1 < t.length && isLatinWordChar(t[i - 1]) && isLatinWordChar(t[i + 1]))
  );
  const OPEN_CLOSE_PAIRS = { "“": "”", "‘": "’", "(": ")", "[": "]" };
  const CLOSE_OPEN_PAIRS = { "”": "“", "’": "‘", ")": "(", "]": "[" };

  const trimWsBounds = (text, s, e) => {
    while (s < e && RE_WS_CHAR.test(text[s])) s += 1;
    while (e > s && RE_WS_CHAR.test(text[e - 1])) e -= 1;
    return [s, e];
  };

  function trimStrayEdgePunctuation(text, rawStart, rawEnd) {
    let [start, end] = [rawStart, rawEnd];
    while (start < end) {
      const prevStart = start;
      const prevEnd = end;
      [start, end] = trimWsBounds(text, start, end);
      if (start >= end) break;
      const slice = text.slice(start, end);
      const first = slice[0];
      const last = slice[slice.length - 1];
      if (RE_EDGE_PUNCT.test(first) || (OPEN_CLOSE_PAIRS[first] && !slice.includes(OPEN_CLOSE_PAIRS[first])) ||
        ((first === '"' || first === "'") && slice.indexOf(first, 1) === -1)) {
        start += 1;
        continue;
      }
      const prevLast = slice.length > 1 ? slice[slice.length - 2] : "";
      const isPluralPoss = prevLast === "s" || prevLast === "S";
      const isTrailingDot = last === "." && !RE_WS_CHAR.test(slice) && slice.length > 1 &&
        prevLast !== "." && !isAbbreviationPeriod(text, end - 1);
      if (RE_EDGE_PUNCT.test(last) || isTrailingDot ||
        (CLOSE_OPEN_PAIRS[last] && !slice.includes(CLOSE_OPEN_PAIRS[last]) && !(last === "’" && isPluralPoss)) ||
        (last === '"' && slice.lastIndexOf('"', slice.length - 2) === -1) ||
        (last === "'" && slice.lastIndexOf("'", slice.length - 2) === -1 && !isPluralPoss)) end -= 1;
      if (start === prevStart && end === prevEnd) break;
    }
    return start < end ? { start, end } : { start: rawStart, end: rawEnd };
  }

  function snapSelectionRange(text, rawStart, rawEnd) {
    if (!text || rawStart < 0 || rawEnd <= rawStart || rawEnd > text.length) return { start: rawStart, end: rawEnd };
    let [start, end] = trimWsBounds(text, rawStart, rawEnd);
    if (start >= end) return { start: rawStart, end: rawEnd };

    const snapEdge = (pos, isEnd) => {
      let tStart = pos;
      let tEnd = pos;
      while (tStart > (isEnd ? start : 0) && isLatinTokenChar(text, tStart - 1)) tStart -= 1;
      while (tEnd < (isEnd ? text.length : end) && isLatinTokenChar(text, tEnd)) tEnd += 1;
      const inside = isEnd ? pos - tStart : tEnd - pos;
      const outside = isEnd ? tEnd - pos : pos - tStart;
      if (isEnd) {
        let before = tStart;
        while (before > start) {
          const ch = text[before - 1];
          if (!RE_SNAP_END_SEP.test(ch) && !(ch === "." && !isAbbreviationPeriod(text, before - 1))) break;
          before -= 1;
        }
        return before > start && inside <= 2 && inside <= outside ? before : tEnd;
      }
      let after = tEnd;
      while (after < end && RE_SNAP_START_SEP.test(text[after])) after += 1;
      return after < end && inside <= 2 && inside <= outside ? after : tStart;
    };
    if (end > start && end < text.length && isLatinWordChar(text[end - 1]) && isLatinWordChar(text[end])) end = snapEdge(end, true);
    if (start > 0 && start < end && isLatinWordChar(text[start - 1]) && isLatinWordChar(text[start])) start = snapEdge(start, false);
    const trimmed = trimStrayEdgePunctuation(text, start, end);
    return trimmed.start < trimmed.end ? trimmed : start < end ? { start, end } : { start: rawStart, end: rawEnd };
  }

  function extractSelectionClip(selectedText, blockText, preferredOffset) {
    let sel = cleanText(selectedText);
    if (!sel) return null;
    const normalizedBlock = normalizeBlockPreservingNewlines(blockText), positions = normalizedBlock ? findAllPositions(normalizedBlock, sel) : [];
    let matchStart = !normalizedBlock ? -1 : !positions.length ? lower(normalizedBlock).indexOf(lower(sel))
      : positions.length === 1 || typeof preferredOffset !== "number" || !Number.isFinite(preferredOffset) ? positions[0]
      : positions.reduce((best, pos) => (Math.abs(pos - preferredOffset) < Math.abs(best - preferredOffset) ? pos : best));
    if (matchStart < 0) return { selected_text: sel, context_sentence: sel, highlight_start: 0, highlight_end: sel.length };
    let matchEnd = matchStart + sel.length;
    const snapped = snapSelectionRange(normalizedBlock, matchStart, matchEnd);
    if (snapped.start >= 0 && snapped.end > snapped.start && snapped.end <= normalizedBlock.length) {
      matchStart = snapped.start; matchEnd = snapped.end; sel = cleanText(normalizedBlock.slice(matchStart, matchEnd));
    }
    let sentStart = 0;
    for (let i = matchStart - 1; i >= 0; i -= 1) {
      const bEnd = sentenceBoundaryEndIndex(normalizedBlock, i);
      if (bEnd !== -1 && bEnd < matchStart) { sentStart = bEnd + 1; break; }
    }
    while (sentStart < matchStart && RE_WS_CHAR.test(normalizedBlock[sentStart])) sentStart += 1;
    const endB = sentenceBoundaryEndIndex(normalizedBlock, matchEnd - 1);
    let sentEnd = endB !== -1 ? endB + 1 : normalizedBlock.length;
    for (let i = matchEnd; endB === -1 && i < normalizedBlock.length; i += 1) {
      const isNl = normalizedBlock[i] === "\n", bEnd = isNl ? i - 1 : sentenceBoundaryEndIndex(normalizedBlock, i);
      if (bEnd !== -1 || isNl) { sentEnd = isNl ? i : bEnd + 1; break; }
    }
    while (sentEnd > matchEnd && RE_WS_CHAR.test(normalizedBlock[sentEnd - 1])) sentEnd -= 1;
    let sentence = normalizedBlock.slice(sentStart, sentEnd).replace(/\n+/g, " ");
    let highlightStart = matchStart - sentStart, highlightEnd = matchEnd - sentStart;
    if (sentence.length > 600 && sel.length < 500) {
      let winStart = Math.max(0, highlightStart - 200), winEnd = Math.min(sentence.length, highlightEnd + 200);
      const ns = winStart > 0 && winStart < highlightStart ? sentence.indexOf(" ", winStart) : -1;
      if (ns !== -1 && ns < highlightStart) winStart = ns + 1;
      const ps = winEnd < sentence.length && winEnd > highlightEnd ? sentence.lastIndexOf(" ", winEnd) : -1;
      if (ps > highlightEnd) winEnd = ps;
      const sliced = sentence.slice(winStart, winEnd);
      sentence = sliced.trim();
      highlightStart = Math.max(0, highlightStart - winStart - (sliced.length - sliced.trimStart().length));
      highlightEnd = Math.min(sentence.length, highlightStart + sel.length);
    }
    if (sentence.slice(highlightStart, highlightEnd) !== sel) {
      const foundIdx = indexOfExactOrCI(sentence, sel);
      if (foundIdx >= 0) { highlightStart = foundIdx; highlightEnd = foundIdx + sel.length; }
    }
    return { selected_text: sel, context_sentence: sentence, highlight_start: highlightStart, highlight_end: highlightEnd };
  }

  const isEditableElement = (node) => walkAncestors(node, 64, (cur) => {
    if (!isEl(cur)) return false;
    const tag = upperTag(cur);
    const ce = cur.getAttribute?.("contenteditable");
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || cur.isContentEditable === true || ce === "" || lower(ce) === "true";
  });

  const safeDecodePathComponent = (raw) => tryRun(() => decodeURIComponent(String(raw || "")), String(raw || ""));
  const normalizeEntityToken = (raw) => {
    const d = safeDecodePathComponent(raw).trim();
    return d ? lower(d.replace(RE_EXT_SUFFIX, "").trim()) : "";
  };
  const normalizeRoutePathname = (p) => lower(safeDecodePathComponent(p).replace(RE_NEXT_DATA_PREFIX, ""));
  const isCatalogPathname = (p) => {
    const n = normalizeRoutePathname(p);
    return n === "/ielts/practice" || n.startsWith("/ielts/practice/");
  };
  const extractSkillSegmentFromPath = (pathname) => {
    const p = normalizeRoutePathname(pathname);
    return ["read", "listen", "write", "speak", "newmock", "mock", "paper"].find((seg) => p.includes(`/${seg}`)) || "";
  };
  const MOCK_SKILL_SEGS = new Set(["mock", "newmock", "paper"]);
  const skillsCompatible = (a, b) => !a || !b || a === b || MOCK_SKILL_SEGS.has(a) || MOCK_SKILL_SEGS.has(b);

  function inferSkillSegmentFromMetadata(obj, rawUrl) {
    if (isObj(obj)) {
      const cat = lower(obj.category || obj.questionType || obj.skill);
      const catHit = SKILL_SPECS.find(([seg, , cKey]) => cat.includes(cKey) || (seg === "speak" && cat.includes("oral")));
      if (catHit) return catHit[0];
      const serial = lower(obj.serialNumber || obj.questionCode || obj.parentQuestionCode);
      const serHit = SKILL_SPECS.find(([, , , sKey]) => serial.includes(sKey));
      if (serHit) return serHit[0];
    }
    const parsed = resolveUrl(rawUrl);
    if (!parsed) return "";
    const catParam = lower(qParamOf(parsed, ["category"]));
    return catParam === "oral" || catParam.includes("speak") ? "speak" : extractSkillSegmentFromPath(parsed.pathname);
  }

  const extractRouteQueryToken = (rawUrl, keys) => normalizeEntityToken(qParamOf(rawUrl || safeHref(), keys));
  const extractRouteResultId = (rawUrl) => {
    const q = extractRouteQueryToken(rawUrl, ROUTE_RESULT_ID_KEYS);
    if (q) return q;
    const p = resolveUrl(rawUrl || safeHref());
    const m = p ? normalizeRoutePathname(p.pathname).match(RE_OBJ_PATH_RESULT) : null;
    const tok = m ? normalizeEntityToken(m[2]) : "";
    return isValidEntity(tok) ? tok : "";
  };
  const extractRouteLabelId = (rawUrl) => extractRouteQueryToken(rawUrl, LABEL_ID_KEYS);

  function extractPathEntity(normPath) {
    const m = normPath.match(/\/ielts\/(read|listen|write|speak)\/([^/?#]+?)(?:\.(?:html\.json|html|json))$/i) ||
      normPath.match(/\/(write)\/report\/([^/?#]+?)(?:\.(?:html\.json|html|json))?(?:\/|$)/i);
    if (!m) return null;
    const tok = normalizeEntityToken(m[2]);
    return isValidEntity(tok) ? { skill: lower(m[1]), tok, isReport: m[0].includes("/report/") } : null;
  }

  function extractPrimaryRouteId(rawUrl) {
    const parsed = resolveUrl(rawUrl || safeHref());
    const normPath = parsed ? normalizeRoutePathname(parsed.pathname) : "";
    if (!normPath || isCatalogPathname(normPath)) return "";
    const qId = normalizeEntityToken(qParamOf(parsed, ENTITY_ID_KEYS));
    if (isValidEntity(qId)) return qId;
    const qCode = normalizeEntityToken(qParamOf(parsed, ["questionCode"]));
    if (isValidEntity(qCode) && (!normPath.includes("/chuguoapi/") || /^\d+$/.test(qCode))) return qCode;
    return extractPathEntity(normPath)?.tok || "";
  }

  function canonicalPageIdentity(rawUrl) {
    const parsed = resolveUrl(rawUrl || safeHref());
    if (!parsed) return "";
    const normPath = normalizeRoutePathname(parsed.pathname);
    if (isCatalogPathname(normPath)) return normPath.replace(/\.(?:html\.json|json|html)$/i, "").replace(/\/+$/, "") || "/";
    const skillSeg = extractSkillSegmentFromPath(normPath);
    const itemQId = normalizeEntityToken(qParamOf(parsed, ENTITY_OR_CODE_KEYS));
    if (skillSeg && isValidEntity(itemQId)) return `${skillSeg}:${itemQId}`;
    const pathEntity = extractPathEntity(normPath);
    if (pathEntity) return pathEntity.isReport ? `write:report:${pathEntity.tok}` : `${pathEntity.skill}:${pathEntity.tok}`;
    const resultId = extractRouteResultId(parsed.href);
    if (skillSeg && resultId) return `${skillSeg}:result:${resultId}`;
    const labelId = normalizeEntityToken(qParamOf(parsed, ["labelId", "lableId"]));
    if (skillSeg && labelId) return `${skillSeg}:label:${labelId}`;
    return normPath.replace(/\/+$/, "") || "/";
  }

  function syncStickyMetaKey(rawUrl) {
    const nextKey = canonicalPageIdentity(rawUrl);
    if (lastPassageKey === null) lastPassageKey = nextKey;
    else if (lastPassageKey !== nextKey) {
      lastPassageKey = nextKey;
      passageEnteredSeq = nextSequence;
      passageEnteredPerfTime = safePerfNow();
    }
    return nextKey;
  }
  lastPassageKey = canonicalPageIdentity(lastObservedHref);
  const initialSsrIdentity = (() => {
    const p = resolveUrl(lastObservedHref);
    if (!p) return { path: "", search: "", canonicalUrl: "", entityId: "", resultId: "", labelId: "" };
    const normTrim = (path) => normalizeRoutePathname(path).replace(RE_TRAILING_SLASH, "").replace(/\/index$/, "") || "/";
    return {
      path: normTrim(p.pathname),
      search: String(p.search || ""),
      canonicalUrl: canonicalRouteUrl(p.href),
      entityId: extractPrimaryRouteId(p.href),
      resultId: extractRouteResultId(p.href),
      labelId: extractRouteLabelId(p.href),
    };
  })();

  const isGenericSiteFallbackTitle = (raw) => {
    const text = cleanText(raw);
    return !text || /出国留学英语考试培训|托福网课.*雅思辅导|gre_gmat_sat_act/i.test(text) ||
      /^新东方(?:在线|雅思)?(?:出国留学)?$/i.test(text) || /^(?:答题结果|加载中|loading\.{0,3}|返回(?:列表|题库|首页|上一页)?)$/i.test(text);
  };

  function normalizeWritingSourceCode(raw) {
    const text = cleanText(raw);
    return !text ? "" : cleanText(
      text
        .replace(RE_WRITE_CODE_1, (_, b, t, k) => `剑${parseInt(b, 10)} Test ${parseInt(t, 10)} Task ${k}`)
        .replace(RE_WRITE_CODE_2, (full, b, t, k) => `${full[0] === " " || full[0] === "/" ? full[0] : ""}剑${parseInt(b, 10)} Test ${parseInt(t, 10)} Task ${k}`)
        .replace(RE_DUP_TASK_LEAD, "$2")
    );
  }

  function cleanSourceTestTitle(raw) {
    let cleaned = cleanText(raw);
    if (!cleaned || isGenericSiteFallbackTitle(cleaned)) return "";
    for (const re of RE_TITLE_STRIPS) cleaned = cleaned.replace(re, "");
    cleaned = normalizeWritingSourceCode(cleaned.trim());
    return !cleaned || isGenericSiteFallbackTitle(cleaned) ? "" : cleaned;
  }

  const hasSpecificSectionToken = (raw) => {
    const t = cleanText(raw);
    return Boolean(t && (
      /\b(?:test|passage|part|section|task)\s*\d+/i.test(t) || /\b(?:t\d+\s*p\d+|p\d+|s\d+)\b/i.test(t) ||
      /第\s*\d+\s*[套篇部分题]/.test(t) || /[小大]作文|模考\s*\d+|\d{4}[/-]\d{1,2}[/-]\d{1,2}/.test(t)
    ));
  };
  const isCoarseBookOnlyTitle = (raw) => {
    const t = cleanText(raw);
    return !t || (!hasSpecificSectionToken(t) && (
      /^(?:剑(?:桥)?(?:雅(?:思)?)?|cambridge(?:\s+ielts)?|c)\s*\d{1,2}$/i.test(t) ||
      /^(?:雅思)?(?:真题|真经|模考|阅读|听力|写作|口语)(?:真题|练习|题库|真经)?$/i.test(t)
    ));
  };
  const isSectionOnlyTitle = (raw) => Boolean(cleanText(raw) &&
    /^(?:(?:reading|listening|writing|speaking)\s+)?(?:test\s*\d+(?:\s*(?:passage|part|section|task)\s*\d+)?|(?:passage|part|section|task)\s*\d+)$/i.test(cleanText(raw))
  );

  function combineTreeAndQuestionName(treeName, questionName) {
    const tree = cleanSourceTestTitle(treeName);
    const qName = cleanSourceTestTitle(questionName);
    if (!tree || !qName) return tree || qName || "";
    if (lower(tree).includes(lower(qName))) return tree;
    return lower(qName).includes(lower(tree)) ? qName : normalizeWritingSourceCode(`${tree} ${qName}`);
  }

  function findStickyMetaBySerialNumber(serialNumber) {
    const target = lower(cleanText(serialNumber));
    let found = null;
    if (target) stickyMetaByKey.forEach((m) => { if (lower(m?.serialNumber) === target) found = m; });
    return found;
  }

  function applyTitleParts(target, patch, overwrite) {
    if (!target || !patch) return;
    const full = cleanSourceTestTitle(patch.fullName || "");
    const tree = cleanSourceTestTitle(patch.treeName || "");
    const qName = cleanSourceTestTitle(patch.questionName || "");
    if (full) {
      if (isCoarseBookOnlyTitle(full)) { if (!target.treeName) target.treeName = full; }
      else if (isSectionOnlyTitle(full)) { if (!target.questionName) target.questionName = full; }
      else if (overwrite || !target.fullName) target.fullName = full;
    }
    if (tree && (!target.treeName || (overwrite && !lower(target.treeName).includes(lower(tree))))) target.treeName = tree;
    if (qName) {
      if (isCoarseBookOnlyTitle(qName)) { if (!target.treeName) target.treeName = qName; }
      else if (!target.questionName || (overwrite && !lower(target.questionName).includes(lower(qName)))) target.questionName = qName;
    }
    const serial = overwrite ? cleanText(patch.serialNumber || "") : "";
    if (serial) target.serialNumber = serial;
  }

  function mergeStickyMeta(key, patch) {
    if (!key || !patch) return;
    let meta = stickyMetaByKey.get(key);
    if (meta) touchLru(stickyMetaByKey, key, meta);
    else {
      stickyMetaByKey.set(key, (meta = { key, treeName: "", questionName: "", fullName: "", serialNumber: "" }));
      evictLruExcept(stickyMetaByKey, MAX_STICKY_META_ENTRIES, (k) => k === lastPassageKey || k === key);
    }
    applyTitleParts(meta, patch, true);
  }

  const extractPagePropsQuestionObject = (pp) => !isObj(pp) ? null
    : (isObj(pp.question) && pp.question) || (isObj(pp.questionInfo) && pp.questionInfo) ||
      (isObj(pp.data?.question) && pp.data.question) || (isObj(pp.data?.questionInfo) && pp.data.questionInfo) || null;

  const readRawNextData = () =>
    tryRun(() => (isObj(window.__NEXT_DATA__) ? window.__NEXT_DATA__ : null), null, "dom_next_data") ||
    tryRun(() => {
      const s = doc()?.getElementById?.("__NEXT_DATA__");
      return s?.textContent ? tryParseJson(s.textContent, "dom_next_data_json") : null;
    }, null, "dom_next_data");

  function nextDataMatchesCurrentRoute(nd) {
    if (!isObj(nd)) return false;
    const parsed = resolveUrl(safeHref());
    if (!parsed) return false;
    const normTrim = (p) => normalizeRoutePathname(p).replace(RE_TRAILING_SLASH, "").replace(/\/index$/, "") || "/";
    const currentPath = normTrim(parsed.pathname);
    if (initialSsrIdentity.path && currentPath !== initialSsrIdentity.path) return false;
    const isSpeak = isSpeakingPath(currentPath);
    const curEntity = extractPrimaryRouteId(parsed.href);
    const curResult = extractRouteResultId(parsed.href);
    const curLabel = extractRouteLabelId(parsed.href);
    if (initialSsrIdentity.canonicalUrl && canonicalRouteUrl(parsed.href) !== initialSsrIdentity.canonicalUrl) return false;
    if ((initialSsrIdentity.entityId || curEntity) && initialSsrIdentity.entityId !== curEntity) return false;
    if (!isSpeak && (initialSsrIdentity.resultId || curResult) && initialSsrIdentity.resultId !== curResult) return false;
    if ((initialSsrIdentity.labelId || curLabel) && initialSsrIdentity.labelId !== curLabel) return false;

    const ndPage = nd.page ? normTrim(nd.page) : "";
    if (ndPage) {
      if (ndPage.includes("[")) {
        const prefix = ndPage.split("/[")[0];
        const dyn = prefix ? normalizeEntityToken(currentPath.slice(prefix.length + 1).split("/")[0]) : "";
        if (prefix && (!currentPath.startsWith(`${prefix}/`) || !isValidEntity(dyn))) return false;
      } else if (ndPage !== currentPath && !currentPath.startsWith(`${ndPage}/`)) return false;
    }
    const q = isObj(nd.query) ? nd.query : {};
    const ppQ = extractPagePropsQuestionObject(nd.props?.pageProps);
    const firstSpk = !ppQ ? extractPagePropsSpeakingList(nd.props?.pageProps)?.[0] || null : null;
    const ndEntity = firstToken(ENTITY_OR_CODE_KEYS, q, ppQ, firstSpk);
    const ndResult = tokenFromObj(q, ROUTE_RESULT_ID_KEYS);
    const ndLabel = firstToken(LABEL_ID_KEYS, q, ppQ, firstSpk);
    if (curEntity && ndEntity && ndEntity !== curEntity) return false;
    if (!isSpeak && curResult && ndResult && ndResult !== curResult) return false;
    if (curLabel && ndLabel && ndLabel !== curLabel) return false;

    const routeHasIds = Boolean(curEntity || (!isSpeak && curResult) || curLabel);
    const ndHasIds = Boolean(ndEntity || ndResult || ndLabel);
    if (routeHasIds && ndHasIds) {
      const matchedEntity = Boolean(curEntity && ndEntity && curEntity === ndEntity);
      const matchedResult = Boolean(!isSpeak && curResult && ndResult && curResult === ndResult);
      const matchedLabel = Boolean(curLabel && ndLabel && curLabel === ndLabel);
      if (!matchedEntity && !matchedResult && !matchedLabel) return false;
    }
    return true;
  }

  const readRouteMatchedNextDataPageProps = () => tryRun(() => {
    const nd = readRawNextData();
    return nd && nextDataMatchesCurrentRoute(nd) && isObj(nd.props?.pageProps) ? nd.props.pageProps : null;
  }, null, "dom_next_data_match");

  const AUDIO_SCALAR_KEYS = ["audioUrl", "audio_url", "audioSrc", "audio_src", "audio", "mp3Url", "mp3_url", "mp3", "mediaUrl", "voiceUrl", "listenUrl"];
  const AUDIO_INFO_KEYS = ["url", "src", "audioUrl", "audio_url", "mp3Url", "mp3_url", "duration", "audioDuration"];
  const AUDIO_WALK_NESTED_KEYS = [...MEDIA_WALK_NESTED_KEYS, "questionInfoList"];

  function copyNonEmptyProps(src, dst, keys) {
    for (const k of keys) if (src[k] != null && src[k] !== "") dst[k] = src[k];
  }

  function forEachAudioScalar(obj, onStr, onArr) {
    for (const k of AUDIO_SCALAR_KEYS) {
      const val = obj[k];
      if (typeof val === "string" && val.trim()) onStr(k, val);
      else if (Array.isArray(val)) {
        const arr = val.slice(0, 12).filter((u) => typeof u === "string" && u.trim());
        if (arr.length) onArr(k, arr);
      }
    }
  }

  function collectAudioUrlsFromObject(rootObj) {
    const col = makeUniqueCollector(30);
    const addUrl = (raw) => col.add(normalizeMediaUrl(raw));
    const scanScalar = (o) => forEachAudioScalar(o, (_, v) => addUrl(v), (_, a) => a.forEach(addUrl));
    walkMediaTree(rootObj, 7, 40, AUDIO_WALK_NESTED_KEYS, (node) => {
      scanScalar(node);
      for (const k of ["url", "src"]) if (typeof node[k] === "string" && isMediaAudioUrl(node[k])) addUrl(node[k]);
      if (isObj(node.audioInfo)) {
        const ai = node.audioInfo;
        const aiUrl = ai.url || ai.audioUrl || ai.audio_url || ai.mp3Url || ai.mp3_url || ai.src;
        if (typeof aiUrl === "string") addUrl(aiUrl);
      } else if (typeof node.audioInfo === "string" && isMediaAudioUrl(node.audioInfo)) addUrl(node.audioInfo);
      if (isObj(node.material)) {
        scanScalar(node.material);
        if (typeof node.material.url === "string" && isMediaAudioUrl(node.material.url)) addUrl(node.material.url);
      }
      if (typeof node.stem === "string" && RE_AUDIO_TAG_HINT.test(node.stem)) {
        RE_AUDIO_SRC_TAG.lastIndex = 0;
        for (let m; (m = RE_AUDIO_SRC_TAG.exec(node.stem)) !== null; ) addUrl(m[1]);
      }
    });
    return col.items;
  }

  const LYRIC_META_KEYS = [
    "sortNum", "sort_num", "index", "part", "section", "startTime", "start_time", "beginTime", "begin_time",
    "start", "start_sec", "endTime", "end_time", "finishTime", "finish_time", "end", "end_sec",
    "speaker", "role", "speakerName", "audioUrl", "audio_url",
  ];
  const compactLyricField = (raw) => Array.isArray(raw) ? raw.slice(0, MAX_LYRIC_ITEMS).map((item) => {
    if (typeof item === "string") return { entext: item.slice(0, 8000) };
    if (!isObj(item)) return {};
    const out = {};
    copyNonEmptyProps(item, out, LYRIC_META_KEYS);
    for (const k of ["entext", "text", "en", "content"]) if (typeof item[k] === "string" && item[k].length) out[k] = item[k].slice(0, 8000);
    return out;
  }) : typeof raw === "string" ? raw.slice(0, MAX_LYRIC_STRING_CHARS) : undefined;

  function copyQuestionMediaFields(src, dst, allowEmptyStem = false) {
    if (!isObj(src) || !dst) return;
    forEachAudioScalar(src, (k, v) => { dst[k] = v; }, (k, a) => { dst[k] = a; });
    copyNonEmptyProps(src, dst, ["duration", "audioDuration", "audio_duration", "audioDurationSec", "audio_duration_sec"]);
    if (isObj(src.audioInfo)) {
      const ai = {};
      copyNonEmptyProps(src.audioInfo, ai, AUDIO_INFO_KEYS);
      if (Object.keys(ai).length) dst.audioInfo = ai;
    } else if (typeof src.audioInfo === "string" && src.audioInfo.trim()) dst.audioInfo = src.audioInfo;
    if (typeof src.stem === "string" && (allowEmptyStem || src.stem.length)) {
      dst.stem = src.stem.slice(0, MAX_STEM_HTML_CHARS);
    }
    const lyric = compactLyricField(src.lyric);
    if (lyric !== undefined) dst.lyric = lyric;
    if (isObj(src.material)) {
      const mat = {};
      const m = src.material;
      copyQuestionMediaFields(m, mat, false);
      for (const k of ["url", "title", "subtitle"]) if (typeof m[k] === "string" && m[k].trim()) mat[k] = m[k];
      if (Object.keys(mat).length) dst.material = mat;
    }
  }

  function compactNextDataQuestion(raw, depth = 0) {
    if (!isObj(raw)) return null;
    const out = {};
    for (const k of [
      "id", "type", "ieltsName", "ieltsTreeName", "paperName", "category", "labelId", "questionName",
      "serialNumber", "questionType", "childQuestionCount", "title", "subtitle", "subTitle", "part", "section",
    ]) if (raw[k] != null) out[k] = raw[k];
    copyQuestionMediaFields(raw, out, true);
    if (Array.isArray(raw.questionIndex)) out.questionIndex = raw.questionIndex.slice(0, MAX_CHILDREN_ITEMS);
    if (isObj(raw.question)) {
      const q = raw.question;
      const qOut = {};
      if (q.type !== undefined) qOut.type = q.type;
      for (const k of ["title", "subtitle", "subTitle"]) if (typeof q[k] === "string") qOut[k] = q[k];
      copyQuestionMediaFields(q, qOut, true);
      if (Array.isArray(q.children)) qOut.children = q.children.slice(0, MAX_CHILDREN_ITEMS);
      out.question = qOut;
    } else if (Array.isArray(raw.children)) out.children = raw.children.slice(0, MAX_CHILDREN_ITEMS);
    if (depth < 2) {
      for (const key of ["parts", "sectionList", "questionList", "materials"]) {
        if (Array.isArray(raw[key]) && raw[key].length) {
          out[key] = raw[key].slice(0, 20).map((p) => compactNextDataQuestion(p, depth + 1)).filter(Boolean);
        }
      }
    }
    if (depth === 0) {
      const audioUrls = collectAudioUrlsFromObject(raw);
      if (audioUrls.length) out.audio_urls = audioUrls;
    }
    return out;
  }

  function extractPagePropsSpeakingList(pp) {
    const rawList = !isObj(pp) ? null
      : Array.isArray(pp.questionInfoList) ? pp.questionInfoList
      : Array.isArray(pp.data?.questionInfoList) ? pp.data.questionInfoList : null;
    if (!rawList?.length) return null;
    const compacted = rawList.slice(0, MAX_CHILDREN_ITEMS).map((rawItem) => {
      if (!isObj(rawItem)) return null;
      const qi = isObj(rawItem.questionInfo) ? rawItem.questionInfo : rawItem;
      const q = isObj(qi.question) ? qi.question : {};
      const parentCode = cleanText(qi.parentQuestionCode || qi.parent_question_code || "");
      const rawListen = q.listenUrl !== undefined ? q.listenUrl : qi.listenUrl;
      const listenUrls = (Array.isArray(rawListen) ? rawListen.slice(0, 8) : typeof rawListen === "string" ? [rawListen] : [])
        .map(normalizeMediaUrl).filter((n) => n && !isExcludedSpeakingAudioUrl(n));
      const qOut = {};
      if (typeof q.stem === "string" && q.stem.length) qOut.stem = q.stem.slice(0, MAX_STEM_HTML_CHARS);
      if (listenUrls.length) qOut.listenUrl = listenUrls;
      if (typeof q.listen_text === "string" && q.listen_text.trim()) qOut.listen_text = q.listen_text.slice(0, 8000);
      if (q.recording_time != null) qOut.recording_time = q.recording_time;
      const out = {
        parentQuestionCode: parentCode, serialNumber: cleanText(qi.serialNumber || qi.questionCode || "") || parentCode,
        ieltsName: qi.ieltsName || pp?.ieltsName || "", questionName: qi.questionName || pp?.questionName || "", question: qOut,
      };
      for (const k of ["id", "labelId", "questionType", "questionIndex"]) if (qi[k] != null) out[k] = qi[k];
      if ((qi.type ?? pp?.type) != null) out.type = qi.type ?? pp?.type;
      return out;
    }).filter(Boolean);
    return compacted.length ? compacted : null;
  }

  const readPagePropsPrimary = (pp) => {
    if (!isObj(pp)) return null;
    const qObj = extractPagePropsQuestionObject(pp);
    const firstSpk = (!qObj && extractPagePropsSpeakingList(pp)?.[0]) || null;
    const eff = qObj || firstSpk;
    if (!eff) return null;
    const serialNumber = cleanText(
      firstSpk?.parentQuestionCode || firstSpk?.serialNumber || qObj?.serialNumber || qObj?.questionCode || ""
    );
    return { qObj, firstSpk, eff, serialNumber };
  };
  const extractCurrentNextDataSpeakingList = () => extractPagePropsSpeakingList(readRouteMatchedNextDataPageProps());
  const extractCurrentNextDataQuestion = () => compactNextDataQuestion(extractPagePropsQuestionObject(readRouteMatchedNextDataPageProps()));

  function extractCurrentNextDataResult(rawUrl) {
    return tryRun(() => {
      const pp = isAutoCaptureResultRoute(rawUrl || safeHref()) ? readRouteMatchedNextDataPageProps() : null;
      if (!pp) return null;
      const objKeys = ["userAnswer", "user_answer", "userResults", "childQuestionCode", "correctAnswer", "correct_answer", "rightAnswer"];
      const isObjItem = (it) => isPlainObj(it) && objKeys.some((k) => it[k] !== undefined);
      const listKeys = ["testResultProcessVos", "userResultList", "resultList", "childResults", "results", "list", "items"];
      const objCands = [
        pp.testResultInfo, pp.resultInfo, pp.result, pp.report,
        pp.data?.testResultInfo, pp.data?.resultInfo, pp.data?.result, pp.data, pp,
      ];
      for (const c of objCands) {
        if (!isObj(c)) continue;
        if (Array.isArray(c)) {
          if (c.some(isObjItem)) return { kind: "objective", resultList: c, resultObj: null };
          continue;
        }
        const list = listKeys.map((k) => c[k]).find((arr) => Array.isArray(arr) && arr.length && arr.some(isObjItem));
        if (list) return { kind: "objective", resultList: list, resultObj: c };
      }
      for (const c of [pp.writingReport, pp.userNote, pp.note, pp.myWriteAnswer, pp.report, pp.data, pp]) {
        const best = isObj(c) ? selectBestWritingRecord(extractWritingRecordsFromBody(c)) : null;
        if (best) return { kind: "writing", record: best };
      }
      return null;
    }, null, "dom_next_data_result");
  }

  function extractNextDataTargetKey(rawUrl, body) {
    const parsed = resolveUrl(rawUrl);
    const fromUrl = parsed ? canonicalPageIdentity(parsed.href) : "";
    if (fromUrl && fromUrl.includes(":")) return fromUrl;
    const pri = readPagePropsPrimary(body?.pageProps);
    if (!pri) return "";
    if (pri.qObj) {
      const qId = tokenFromObj(pri.qObj, ENTITY_OR_CODE_KEYS);
      const skillSeg = inferSkillSegmentFromMetadata(pri.qObj, rawUrl);
      if (skillSeg && isValidEntity(qId)) return `${skillSeg}:${qId}`;
    }
    const spkId = pri.firstSpk ? tokenFromObj(pri.firstSpk, ["id", "labelId", "parentQuestionCode"]) : "";
    return isValidEntity(spkId) ? `speak:${spkId}` : "";
  }

  function extractNetworkEntryMetadata(rawUrl, body) {
    if (!isObj(body)) return null;
    const lowerUrl = lower(rawUrl), parsedUrl = resolveUrl(rawUrl), qParam = (keys) => qParamOf(parsedUrl, keys);
    const routeResultId = extractRouteResultId(rawUrl), routeLabelId = extractRouteLabelId(rawUrl);
    const queryEntityId = normalizeEntityToken(qParam(ENTITY_ID_KEYS));
    const buildMeta = (kind, fields) => ({ kind, targetKey: "", entityId: "", resultId: routeResultId, labelId: routeLabelId, skillSeg: "", serialNumber: "", fullName: "", treeName: "", questionName: "", ...fields });
    const pickTitle = (a, b, serialNumber, extraFull) => {
      const treeName = cleanSourceTestTitle(a?.ieltsTreeName || b?.ieltsTreeName || "");
      let fullName = cleanSourceTestTitle(a?.ieltsName || a?.paperName || a?.paper_name || b?.ieltsName || b?.paperName || b?.paper_name || extraFull || "");
      let questionName = cleanSourceTestTitle(a?.questionName || b?.questionName || "");
      if ((!questionName || isCoarseBookOnlyTitle(questionName)) && serialNumber) {
        const fromCode = normalizeWritingSourceCode(serialNumber);
        if (fromCode && lower(fromCode) !== lower(serialNumber)) { if (!fullName || isCoarseBookOnlyTitle(fullName)) fullName = fromCode; questionName = fromCode; }
      }
      return fullName || treeName || questionName || serialNumber ? { treeName, fullName, questionName } : null;
    };
    const buildFromPair = (kind, a, b, serialNumber, extra, extraFull) => {
      const title = pickTitle(a, b, serialNumber, extraFull);
      return title ? buildMeta(kind, { serialNumber, ...extra, ...title }) : null;
    };
    if (lowerUrl.includes("/_next/data/")) {
      const pp = isObj(body.pageProps) ? body.pageProps : null;
      if (!pp) return null;
      const pri = readPagePropsPrimary(pp), eff = pri?.eff || null;
      return buildFromPair("next_data", eff, pp, pri?.serialNumber || "", {
        targetKey: extractNextDataTargetKey(rawUrl, body), entityId: extractPrimaryRouteId(rawUrl) || tokenFromObj(eff, ENTITY_OR_CODE_KEYS),
        labelId: routeLabelId || tokenFromObj(eff, LABEL_ID_KEYS), skillSeg: pri?.firstSpk ? "speak" : inferSkillSegmentFromMetadata(pri?.qObj, rawUrl),
      }, pp.labelName);
    }
    if (lowerUrl.includes("orderquestionlist")) {
      const pid = normalizeEntityToken(qParam(["parentLabelId", "labelId", "id"]));
      return pid ? buildMeta("order_question_list", { targetKey: `speak:${pid}`, entityId: pid, resultId: "", labelId: pid, skillSeg: "speak" }) : null;
    }
    const data = unwrapDataObj(body) || body;
    if (lowerUrl.includes("getieltstreename")) {
      const treeName = cleanSourceTestTitle(data.ieltsTreeName || ""), questionName = cleanSourceTestTitle(data.questionName || "");
      if (!treeName && !questionName) return null;
      const serialNumber = cleanText(qParam(["questionCode"]) || data.serialNumber || data.questionCode || "");
      return buildMeta("tree_name", {
        entityId: queryEntityId, labelId: routeLabelId || tokenFromObj(data, LABEL_ID_KEYS),
        skillSeg: inferSkillSegmentFromMetadata({ serialNumber, category: data.category, questionType: data.questionType }, ""), serialNumber, treeName, questionName,
      });
    }
    const buildNamed = (kind, rawName, extra) => {
      const fullName = cleanSourceTestTitle(rawName || "");
      return fullName ? buildMeta(kind, { resultId: routeResultId || tokenFromObj(data, RESULT_ID_KEYS), skillSeg: inferSkillSegmentFromMetadata(data, rawUrl), fullName, ...extra }) : null;
    };
    if (isQuestionEndpointUrl(lowerUrl, false)) {
      const batchFirst = Array.isArray(body.data) && isObj(body.data[0]) ? body.data[0] : null;
      const baseData = batchFirst || data;
      const qInfo = isObj(baseData.questionInfo) ? baseData.questionInfo : baseData;
      const serial = cleanText(qInfo.serialNumber || baseData.serialNumber || qInfo.questionCode || baseData.questionCode || qParam(["questionCode"]) || "");
      const entityId = queryEntityId || firstToken(ENTITY_ID_KEYS, qInfo, baseData);
      const skillSeg = inferSkillSegmentFromMetadata(qInfo, rawUrl) || inferSkillSegmentFromMetadata(baseData, rawUrl) || inferSkillSegmentFromMetadata({ serialNumber: serial }, "");
      return buildFromPair("question_data", qInfo, baseData, serial, { targetKey: skillSeg && entityId ? `${skillSeg}:${entityId}` : "", entityId, labelId: routeLabelId || firstToken(LABEL_ID_KEYS, qInfo, baseData), skillSeg });
    }
    if (lowerUrl.includes("getmockreport")) return buildNamed("mock_report", data.labelName || data.paperName || data.paper_name || data.examName || data.ieltsName, { entityId: normalizeEntityToken(qParam(["id", "paperId"])), labelId: routeLabelId || tokenFromObj(data, LABEL_ID_KEYS) });
    if (isWritingApiUrl(lowerUrl) || lowerUrl.includes("getteachermodelessay")) {
      const records = extractWritingRecordsFromBody(body), bestRec = selectBestWritingRecord(records) || records[0] || data;
      const serial = cleanText(bestRec?.serialNumber || bestRec?.questionCode || data.serialNumber || data.questionCode || qParam(["questionCode", "serialNumber"]) || "");
      const entityId = queryEntityId || firstToken(["questionId", "question_id"], bestRec, data);
      return buildFromPair("writing_api", bestRec, data, serial, { targetKey: entityId ? `write:${entityId}` : "", entityId, resultId: routeResultId || firstToken(RESULT_ID_KEYS, bestRec, data), skillSeg: "write" });
    }
    return buildNamed("generic", data.paperName || data.paper_name || data.ieltsName || data.labelName, { entityId: queryEntityId || tokenFromObj(data, ENTITY_ID_KEYS) });
  }

  function buildCurrentRouteContext(rawHref) {
    const href = rawHref || safeHref();
    const normPath = normPathOf(href);
    const key = syncStickyMetaKey(href);
    const isMockMulti = isMockMultiPath(normPath);
    const isSpeakRoute = isSpeakingPath(normPath);
    const isSpeakPart23 = isSpeakRoute && lower(qParamOf(href, ["type"])) === "part23";
    return {
      href, key, isCatalog: isCatalogPathname(normPath), skillSeg: extractSkillSegmentFromPath(normPath),
      entityId: extractPrimaryRouteId(href), resultId: extractRouteResultId(href),
      resultId2: extractRouteQueryToken(href, ["test2", "resultId2", "testResultId2"]),
      labelId: extractRouteLabelId(href),
      isMockMulti, isSpeakRoute, isSpeakPart23, isMultiEntity: isMockMulti || isSpeakPart23,
      serialNumber: stickyMetaByKey.get(key)?.serialNumber ||
        readPagePropsPrimary(readRouteMatchedNextDataPageProps())?.serialNumber || "",
    };
  }

  function serialNumbersConflict(metaSerial, ctxSerial, ctx) {
    const a = lower(metaSerial || "").trim();
    const b = lower(ctxSerial || "").trim();
    if (!a || !b || a === b) return false;
    // On result/analysis/detail/report routes without a single-passage entityId in the URL,
    // multi-part Listening/Reading pages load sibling parts of the same test (e.g. *_p1, *_p2, *_p3, *_p4).
    if (!ctx?.entityId && ctx?.resultId && (ctx.skillSeg === "listen" || ctx.skillSeg === "read")) {
      const stripPart = (s) => s.replace(/(?:[-_]+(?:part|passage|section|sec|[ps])0*[1-4])$/i, "");
      const baseA = stripPart(a), baseB = stripPart(b);
      if (baseA && baseB && baseA !== a && baseB !== b && baseA === baseB) return false;
    }
    return true;
  }

  function metaConflictsWithCurrentRoute(meta, ctx) {
    if (!meta || !ctx || !skillsCompatible(meta.skillSeg, ctx.skillSeg)) return true;
    return (!ctx.isMultiEntity && meta.entityId && ctx.entityId && meta.entityId !== ctx.entityId) ||
      hasConflictingResultId(meta.resultId, ctx) ||
      (!ctx.isSpeakPart23 && meta.labelId && ctx.labelId && meta.labelId !== ctx.labelId) ||
      Boolean(!ctx.isMultiEntity && serialNumbersConflict(meta.serialNumber, ctx.serialNumber, ctx));
  }

  function updateStickyMetaFromNetworkEntry(rawUrl, body, seq, requestPassageKey, precomputedMeta) {
    tryRun(() => {
      const ctx = buildCurrentRouteContext(safeHref());
      const meta = precomputedMeta !== undefined ? precomputedMeta : extractNetworkEntryMetadata(rawUrl, body);
      if (!meta) return;
      if (meta.kind === "next_data") return meta.targetKey && mergeStickyMeta(meta.targetKey, meta);
      const isCurSeq = (typeof seq !== "number" || seq > passageEnteredSeq) &&
        (!requestPassageKey || !ctx.key || requestPassageKey === ctx.key);
      const canAlsoMergeCur = Boolean(ctx.key && !ctx.isCatalog && isCurSeq && !metaConflictsWithCurrentRoute(meta, ctx));
      const bySerial = meta.serialNumber ? findStickyMetaBySerialNumber(meta.serialNumber) : null;
      if (bySerial) {
        mergeStickyMeta(bySerial.key, meta);
        if (canAlsoMergeCur && ctx.key !== bySerial.key && !ctx.entityId && meta.kind === "question_data") mergeStickyMeta(ctx.key, meta);
      } else if (meta.targetKey) {
        mergeStickyMeta(meta.targetKey, meta);
        if (canAlsoMergeCur && ctx.key !== meta.targetKey) mergeStickyMeta(ctx.key, meta);
      } else if (meta.entityId && ctx.entityId && meta.entityId !== ctx.entityId) {
        const isolatedSkill = meta.skillSeg || ctx.skillSeg;
        if (isolatedSkill) mergeStickyMeta(`${isolatedSkill}:${meta.entityId}`, meta);
      } else if (canAlsoMergeCur) mergeStickyMeta(ctx.key, meta);
    }, undefined, "net_sticky_meta");
  }

  function networkEntryMatchesCurrentPage(entry, meta, ctx) {
    if (!entry || !meta || !ctx || ctx.isCatalog) return false;
    if (meta.kind === "next_data") {
      return meta.targetKey && ctx.key ? meta.targetKey === ctx.key
        : Boolean(meta.entityId && ctx.entityId && meta.entityId === ctx.entityId && skillsCompatible(meta.skillSeg, ctx.skillSeg));
    }
    if (metaConflictsWithCurrentRoute(meta, ctx)) return false;
    if (meta.targetKey && ctx.key && ctx.entityId) return meta.targetKey === ctx.key;
    if (meta.entityId && ctx.entityId) return meta.entityId === ctx.entityId;
    if (meta.serialNumber) {
      if (ctx.serialNumber) return lower(meta.serialNumber) === lower(ctx.serialNumber);
      const owner = findStickyMetaBySerialNumber(meta.serialNumber);
      if (owner?.key && ctx.key && owner.key !== ctx.key) return false;
    }
    if (entry.__requestPassageKey && ctx.key && entry.__requestPassageKey !== ctx.key) return false;
    if (!ctx.isMockMulti && entry.__passageKey && ctx.key && passageKeysConflict(ctx.key, entry.__passageKey)) return false;
    return entry.__seq > passageEnteredSeq;
  }

  const resolveCompleteFromAccumulator = (acc) =>
    acc.fullName && !isCoarseBookOnlyTitle(acc.fullName) && !isSectionOnlyTitle(acc.fullName)
      ? (acc.questionName ? combineTreeAndQuestionName(acc.fullName, acc.questionName) : acc.fullName)
      : acc.treeName && acc.questionName ? combineTreeAndQuestionName(acc.treeName, acc.questionName) : "";

  const TEST_TITLE_HINT_RE = /(?:剑(?:桥)?(?:雅(?:思)?)?|cambridge|真题|模考|真经)/i;
  const isLikelyHeadingTestTitle = (cleaned, existingTree) => Boolean(cleaned) && (
    (existingTree && lower(cleaned).includes(lower(existingTree))) ||
    (!/^questions?\s*\d+/i.test(cleaned) && (hasSpecificSectionToken(cleaned) || TEST_TITLE_HINT_RE.test(cleaned)))
  );

  function tryRefineWithDomCandidate(acc, rawCandidate, isStrictHeading) {
    const cleaned = cleanSourceTestTitle(rawCandidate);
    if (!cleaned) return "";
    const candLower = lower(cleaned);
    const refineSingle = (existing, onMerge) => {
      const exLower = lower(existing);
      return candLower === exLower || exLower.includes(candLower) ? "" : candLower.includes(exLower) ? cleaned : onMerge();
    };
    if (acc.treeName && !acc.questionName) {
      return refineSingle(acc.treeName, () => {
        if (!isCoarseBookOnlyTitle(acc.treeName)) {
          return isSectionOnlyTitle(cleaned) ? combineTreeAndQuestionName(acc.treeName, cleaned) : "";
        }
        const skip = isCoarseBookOnlyTitle(cleaned) || (isStrictHeading && !isLikelyHeadingTestTitle(cleaned, acc.treeName));
        return skip ? "" : combineTreeAndQuestionName(acc.treeName, cleaned);
      });
    }
    if (acc.questionName && !acc.treeName) {
      return refineSingle(acc.questionName, () => (!isStrictHeading || isLikelyHeadingTestTitle(cleaned, "")) &&
        (isCoarseBookOnlyTitle(cleaned) || TEST_TITLE_HINT_RE.test(cleaned)) ? combineTreeAndQuestionName(cleaned, acc.questionName) : "");
    }
    if (isStrictHeading && !isLikelyHeadingTestTitle(cleaned, "")) return "";
    if (isCoarseBookOnlyTitle(cleaned)) {
      acc.treeName = acc.treeName || cleaned;
      return "";
    }
    if (isSectionOnlyTitle(cleaned)) {
      acc.questionName = acc.questionName || cleaned;
      return "";
    }
    return cleaned;
  }

  function inferSourceTestName(pageTitle, headings, precomputedNextQ) {
    const ctx = buildCurrentRouteContext(safeHref());
    const persist = (title) => {
      if (title && !isCoarseBookOnlyTitle(title) && !isSectionOnlyTitle(title) &&
        ctx && !ctx.isCatalog && ctx.key?.includes(":") && !ctx.isMockMulti) {
        mergeStickyMeta(ctx.key, { fullName: title, serialNumber: ctx.serialNumber || "" });
      }
      return title;
    };
    const acc = { fullName: "", treeName: "", questionName: "" };
    const absorb = (patch, ser) => {
      if (!ctx.serialNumber && ser) ctx.serialNumber = cleanText(ser);
      applyTitleParts(acc, patch, false);
      return resolveCompleteFromAccumulator(acc);
    };
    const pp = precomputedNextQ === undefined ? readRouteMatchedNextDataPageProps() : null;
    const pri = pp ? readPagePropsPrimary(pp) : null;
    const nextQ = precomputedNextQ !== undefined ? precomputedNextQ : pri && (pri.qObj || {
      ieltsName: pri.firstSpk.ieltsName || pp.ieltsName, paperName: pp.paperName,
      ieltsTreeName: pp.ieltsTreeName, questionName: pp.questionName || pri.firstSpk.questionName,
      serialNumber: pri.serialNumber,
    });
    if (nextQ) {
      absorb({
        fullName: nextQ.ieltsName || nextQ.paperName || "",
        treeName: nextQ.ieltsTreeName || "", questionName: nextQ.questionName || "",
      }, nextQ.serialNumber);
    }
    const sticky = ctx.key ? stickyMetaByKey.get(ctx.key) : null;
    if (sticky) absorb(sticky, sticky.serialNumber);
    let resolved = resolveCompleteFromAccumulator(acc);
    if (resolved) return persist(resolved);

    const pinned = ctx.key && pinnedCacheByPassage.has(ctx.key) ? Array.from(pinnedCacheByPassage.get(ctx.key).values()) : [];
    const scanEntries = pinned.concat(networkCache);
    for (let i = scanEntries.length - 1; i >= 0; i -= 1) {
      const entry = scanEntries[i];
      const meta = getEntryMeta(entry);
      if (meta && networkEntryMatchesCurrentPage(entry, meta, ctx)) {
        if ((resolved = absorb(meta, meta.serialNumber))) return persist(resolved);
      }
    }
    const fromSerial = ctx.serialNumber ? normalizeWritingSourceCode(ctx.serialNumber) : "";
    if (fromSerial && lower(fromSerial) !== lower(ctx.serialNumber)) {
      if ((resolved = absorb({ fullName: fromSerial }))) return persist(resolved);
    }

    const domSels = [
      '[class*="Result_banner-title__"]', ".paper-title",
      '[class*="style_content-area__"] [class*="style_title__"] [class*="style_text1__"]', '[class*="style_header-left__"]',
    ];
    for (const sel of domSels) {
      if ((resolved = tryRefineWithDomCandidate(acc, elementText(safeQueryFirst(sel)), false))) return persist(resolved);
    }
    for (const h of asArr(headings)) if ((resolved = tryRefineWithDomCandidate(acc, h, true))) return persist(resolved);
    const tail = tryRefineWithDomCandidate(acc, pageTitle, false) ||
      combineTreeAndQuestionName(acc.fullName || acc.treeName, acc.questionName);
    return persist(tail);
  }

  const getExpandedSelection = (d) => {
    const sel = window.getSelection?.() || d?.getSelection?.() || null;
    return sel && !sel.isCollapsed && sel.rangeCount > 0 ? sel : null;
  };

  function getActiveSelectionRange(d) {
    const sel = getExpandedSelection(d);
    const range = sel ? sel.getRangeAt?.(0) || null : null;
    return range && !range.collapsed ? { sel, range } : null;
  }

  function extractSelectionFromDOM() {
    return tryRun(() => {
      const d = doc();
      const active = getActiveSelectionRange(d);
      const selectedText = active ? cleanText(active.sel.toString?.() || "") : "";
      if (!selectedText) return null;
      const { sel, range } = active;
      const hasArea = (r) => Boolean(r && (Number(r.width || 0) > 0 || Number(r.height || 0) > 0));
      let rectObj = range.getBoundingClientRect?.() || null;
      if (!hasArea(rectObj) && typeof range.getClientRects === "function") {
        rectObj = Array.from(range.getClientRects() || []).find(hasArea) || rectObj;
      }
      if (!hasArea(rectObj)) return null;
      const rect = {
        x: Number.isFinite(rectObj.x) ? Number(rectObj.x) : Number(rectObj.left || 0),
        y: Number.isFinite(rectObj.y) ? Number(rectObj.y) : Number(rectObj.top || 0),
        width: Number(rectObj.width || 0), height: Number(rectObj.height || 0),
      };
      const containerNode = range.commonAncestorContainer || sel.anchorNode || null;
      let blockEl = isEl(containerNode) ? containerNode : containerNode?.parentElement || containerNode?.parentNode || null;
      if (typeof blockEl?.closest === "function") {
        const cls = clsSel(["lyric-item", "lyric-line", "sentence", "paragraph", "stem-question"]);
        const sem = blockEl.closest(`p, li, blockquote, td, th, dd, dt, h1, h2, h3, h4, ${cls}`);
        blockEl = (sem && sem !== d?.body ? sem : blockEl.closest("article, section, div")) || blockEl;
      }
      let rawBlockText = blockEl ? fastText(stripHiddenAndClutterFromClone(blockEl) || blockEl) : strVal(containerNode?.textContent);
      if (!rawBlockText || cleanText(rawBlockText).length < selectedText.length) rawBlockText = selectedText;
      let preferredOffset;
      if (blockEl && range.startContainer && typeof d?.createRange === "function") {
        tryRun(() => {
          const pre = d.createRange();
          pre.selectNodeContents(blockEl);
          pre.setEnd(range.startContainer, range.startOffset);
          preferredOffset = normalizeBlockPreservingNewlines(pre.toString()).length;
        });
      }
      if (preferredOffset === undefined && range.startContainer?.nodeType === 3 && typeof range.startOffset === "number" &&
        cleanText(String(range.startContainer.nodeValue || range.startContainer.textContent || "")) === cleanText(rawBlockText)) {
        preferredOffset = range.startOffset;
      }
      const clip = extractSelectionClip(selectedText, rawBlockText, preferredOffset);
      if (!clip) return null;
      const sourceUrl = safeHref();
      const pageTitle = cleanText(d?.title || "");
      const headings = safeQueryAll("h1, h2, h3").slice(0, 6).map((n) => elementText(n)).filter(Boolean);
      const inferredSkill = inferSkillHint(sourceUrl, pageTitle, headings);
      const textMap = getNormalizedTextMap();
      captureSelectionSnapshotFromDOM(textMap, range, selectedText);
      const hlState = getPageHighlightState(textMap);
      return {
        ...clip, skill: inferredSkill === "unknown" ? "reading" : inferredSkill,
        source_test: inferSourceTestName(pageTitle, headings), source_url: sourceUrl,
        is_fully_highlighted: hlState.selection_is_fully_highlighted, overlaps_highlight: hlState.selection_is_fully_highlighted,
        page_highlight_count: hlState.count, rect,
      };
    }, null, "selection_extract");
  }

  const isPureModeActive = () => tryRun(() => Boolean(doc()?.documentElement?.classList?.contains("ielts-wb-pure")), false);

  function postSelectionMessage(payload) {
    const handler = getMessageHandler("ieltsWorkbenchSelection");
    if (!handler || (payload === null && !lastSelectionWasActive)) return;
    if (payload === null) {
      lastSelectionWasActive = false;
      lastSelectionPayloadHash = "";
      return tryRun(() => handler.postMessage(null), undefined, "ipc_selection");
    }
    const r = isObj(payload.rect) ? payload.rect : {};
    const fullyHl = typeof payload.is_fully_highlighted === "boolean" ? payload.is_fully_highlighted : Boolean(payload.overlaps_highlight);
    const selHash = fnv1aHex([
      payload.selected_text || "", payload.context_sentence || "", payload.highlight_start || 0, payload.highlight_end || 0,
      fullyHl ? "1" : "0", payload.page_highlight_count || 0,
      Math.round(Number(r.x || 0)), Math.round(Number(r.y || 0)), Math.round(Number(r.width || 0)), Math.round(Number(r.height || 0)),
    ].join("\u001F"));
    if (lastSelectionWasActive && selHash === lastSelectionPayloadHash) return;
    lastSelectionWasActive = true;
    lastSelectionPayloadHash = selHash;
    tryRun(() => handler.postMessage(payload), undefined, "ipc_selection");
  }

  const clearSelectionNotification = () => {
    clearTimer("selection");
    postSelectionMessage(null);
  };

  const isCurrentSelectionEditable = () => tryRun(() => {
    const sel = getExpandedSelection();
    const range = sel ? tryRun(() => sel.getRangeAt(0), null) : null;
    const nodes = [sel?.anchorNode, sel?.focusNode, range?.startContainer, range?.endContainer, range?.commonAncestorContainer];
    if (sel && nodes.some(isEditableElement)) return true;
    const activeEl = doc()?.activeElement || null;
    return Boolean(activeEl && isEditableElement(activeEl) && (!sel || !range || !cleanText(sel.toString?.() || "")));
  }, false);

  function emitCurrentSelectionIfValid() {
    if (!isPureModeActive() || isCurrentSelectionEditable()) return postSelectionMessage(null);
    const clip = extractSelectionFromDOM();
    postSelectionMessage(clip && clip.selected_text.length <= 600 ? clip : null);
  }

  function scheduleSelectionSync() {
    if (!isPureModeActive() || !getMessageHandler("ieltsWorkbenchSelection")) return;
    if (!lastSelectionWasActive && !tryRun(() => getExpandedSelection(), null)) return clearTimer("selection");
    setTimer("selection", SELECTION_DEBOUNCE_MS, emitCurrentSelectionIfValid);
  }

  function installLiveSelectionListeners() {
    tryRun(() => {
      const d = doc();
      if (typeof d?.addEventListener !== "function" || (!getMessageHandler("ieltsWorkbenchSelection") && !getMessageHandler("ieltsWorkbenchQuickSaveSelection"))) return;
      const on = (t, ev, fn, opts = { capture: true, passive: true }) => t?.addEventListener?.(ev, fn, opts);
      const onPure = (t, ev, fn, opts) => on(t, ev, (e) => { if (isPureModeActive()) fn(e); }, opts);
      const clearEditable = (evt) => {
        if (!evt?.target || !isEditableElement(evt.target) || !isCurrentSelectionEditable()) return false;
        if (lastSelectionWasActive) clearSelectionNotification();
        return true;
      };
      const onMouseUp = (isWin) => (evt) => {
        if (isWin && !isPointerSelecting) return;
        isPointerSelecting = false;
        if (isPureModeActive() && evt?.button !== 2 && (isWin || !clearEditable(evt))) scheduleSelectionSync();
      };
      on(d, "mouseup", onMouseUp(false)); on(window, "mouseup", onMouseUp(true));
      on(window, "blur", () => { isPointerSelecting = false; }, { passive: true });
      onPure(d, "keyup", (evt) => (evt?.key === "Escape" ? clearSelectionAll(false) : !clearEditable(evt) && scheduleSelectionSync()));
      onPure(d, "mousedown", (evt) => {
        if (evt?.button === 2) {
          recordContextHighlightAtPoint(evt.clientX, evt.clientY);
          if (getMessageHandler("ieltsWorkbenchSelection")) { clearTimer("selection"); emitCurrentSelectionIfValid(); }
          return;
        }
        isPointerSelecting = true; clearSelectionAll(false);
      });
      onPure(d, "selectionchange", () => {
        if (!isPointerSelecting) tryRun(() => {
          if (!getExpandedSelection() || isCurrentSelectionEditable()) { if (lastSelectionWasActive) clearSelectionNotification(); }
          else scheduleSelectionSync();
        });
      }, { passive: true });
      onPure(d, "keydown", (evt) => {
        if (!evt || (!evt.metaKey && evt.key !== "Escape")) return;
        if (evt.key === "Escape") return clearSelectionAll(false);
        if (!evt.metaKey || evt.ctrlKey || evt.altKey || isCurrentSelectionEditable()) return;
        const k = lower(evt.key), consume = () => { evt.preventDefault?.(); evt.stopPropagation?.(); };
        if (k === "s") {
          const clip = extractSelectionFromDOM();
          const quickSave = clip && clip.selected_text.length <= 600 ? getMessageHandler("ieltsWorkbenchQuickSaveSelection") : null;
          if (!quickSave) return;
          consume(); clearTimer("selection"); lastSelectionWasActive = false; lastSelectionPayloadHash = "";
          tryRun(() => quickSave.postMessage(clip), undefined, "ipc_quick_save");
        } else if (k === "e") {
          const sel = window.getSelection?.();
          if (!sel || sel.isCollapsed) return;
          consume();
          const textMap = getNormalizedTextMap();
          const res = isSelectionFullyHighlighted(textMap)
            ? removeHighlightsInCurrentSelection(undefined, textMap)
            : highlightCurrentSelection(undefined, textMap);
          if (res) tryRun(() => getMessageHandler("ieltsWorkbenchQuickHighlight")?.postMessage(res), undefined, "ipc_quick_highlight");
        }
      }, true);
      on(d, "scroll", () => { if (lastSelectionWasActive) clearSelectionNotification(); });
      on(d, "click", () => {
        if (!isDocumentHidden() && hasSavedHighlightsForCurrentPage()) schedulePostActionHighlightVerify(120);
      });
    }, undefined, "selection_install");
  }

  const HIGHLIGHT_BLOCK_TAGS = new Set([
    "ADDRESS", "ARTICLE", "ASIDE", "BLOCKQUOTE", "DD", "DETAILS", "DIALOG", "DIV", "DL", "DT", "FIELDSET",
    "FIGCAPTION", "FIGURE", "FOOTER", "FORM", "H1", "H2", "H3", "H4", "H5", "H6", "HEADER", "HR", "LI",
    "MAIN", "NAV", "OL", "P", "PRE", "SECTION", "SUMMARY", "TABLE", "TBODY", "TD", "TFOOT", "TH", "THEAD", "TR", "UL",
  ]);
  const HIGHLIGHT_BLOCK_DISPLAYS = new Set([
    "block", "flex", "grid", "list-item", "table", "table-row", "table-cell", "table-caption", "flow-root",
  ]);
  const HIGHLIGHT_SKIPPED_TAGS = new Set([
    "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "INPUT", "TEXTAREA", "SELECT", "OPTION",
    "SVG", "MATH", "IFRAME", "OBJECT", "EMBED", "AUDIO", "VIDEO", "CANVAS",
  ]);

  const normalizeHighlightRaw = (raw) =>
    String(raw || "").replace(RE_ZERO_WIDTH, "").replace(RE_NBSP, " ").replace(RE_WS, " ");
  const cleanHighlightText = (raw) => normalizeHighlightRaw(raw).trim();
  const getHighlightStorageKey = (rawUrl) => {
    const id = canonicalPageIdentity(rawUrl || safeHref());
    return id ? `${HIGHLIGHT_STORAGE_PREFIX}${id}` : "";
  };
  const newHighlightId = () => `hl_${Date.now()}_${Math.floor(Math.random() * 100000)}`;

  let hlCache = { key: "", raw: "", items: [] };
  const setInMemoryHighlights = (key, items) => {
    if (!key) return;
    if (!items?.length) inMemoryHighlightsByKey.delete(key);
    else touchLru(inMemoryHighlightsByKey, key, items.slice(), MAX_IN_MEMORY_HIGHLIGHT_KEYS);
  };
  const filterValidHighlightItems = (items) =>
    asArr(items).filter((it) => it && typeof it.text === "string" && cleanHighlightText(it.text).length > 0);
  const getLocalStorage = () => tryRun(() => (typeof window.localStorage !== "undefined" ? window.localStorage : null), null);

  function loadHighlightsFromStorage(rawUrl) {
    const key = getHighlightStorageKey(rawUrl);
    if (!key) return [];
    const readMem = () => asArr(inMemoryHighlightsByKey.get(key)).slice();
    if (storageWriteFailedKeys.has(key)) return readMem();
    const res = tryRun(() => {
      const ls = getLocalStorage();
      if (!ls) return null;
      const raw = ls.getItem(key);
      if (!raw) { if (key === hlCache.key) hlCache = { key, raw: "", items: [] }; inMemoryHighlightsByKey.delete(key); return []; }
      if (key === hlCache.key && raw === hlCache.raw) return hlCache.items.slice();
      const filtered = filterValidHighlightItems(JSON.parse(raw));
      hlCache = { key, raw, items: filtered }; setInMemoryHighlights(key, filtered);
      return filtered.slice();
    }, null, "highlight_load");
    return res !== null ? res : readMem();
  }

  function saveHighlightsToStorage(items, rawUrl) {
    const key = getHighlightStorageKey(rawUrl);
    if (!key) return false;
    const cleaned = filterValidHighlightItems(items).slice(-MAX_PAGE_HIGHLIGHTS);
    setInMemoryHighlights(key, cleaned); hlCache = { key, raw: "", items: cleaned.slice() };
    const markFailed = () => { storageWriteFailedKeys.add(key); capCollectionSize(storageWriteFailedKeys, 64); };
    try {
      const ls = getLocalStorage();
      if (!ls) { hlCache.raw = cleaned.length ? JSON.stringify(cleaned) : ""; markFailed(); return true; }
      if (!cleaned.length) ls.removeItem(key);
      else ls.setItem(key, (hlCache.raw = JSON.stringify(cleaned)));
      storageWriteFailedKeys.delete(key);
    } catch (err) { recordBridgeError("highlight_save", err); markFailed(); hlCache.raw = ""; }
    return true;
  }

  function hasSavedHighlightsForCurrentPage() {
    const key = getHighlightStorageKey();
    if (!key) return false;
    if (hlCache.key === key) return hlCache.items.length > 0;
    if (inMemoryHighlightsByKey.has(key)) return asArr(inMemoryHighlightsByKey.get(key)).length > 0;
    return loadHighlightsFromStorage().length > 0;
  }

  function withInternalHighlightDomMutation(fn) {
    if (sharedMutationObserver && typeof sharedMutationObserver.takeRecords === "function") {
      const pre = tryRun(() => sharedMutationObserver.takeRecords(), null);
      if (Array.isArray(pre) && pre.length) dispatchSharedMutations(pre);
    }
    isApplyingInternalAnonWrap = true;
    try {
      const out = fn();
      if (sharedMutationObserver && typeof sharedMutationObserver.takeRecords === "function") {
        const internalRecs = tryRun(() => sharedMutationObserver.takeRecords(), null);
        if (Array.isArray(internalRecs) && internalRecs.length) dispatchSharedMutations(internalRecs);
      }
      return out;
    } finally {
      isApplyingInternalAnonWrap = false;
    }
  }

  function ensureHighlightStyleInjected() {
    return tryRun(() => {
      const d = doc();
      if (typeof d?.createElement !== "function") return false;
      const cssText =
        `${HIGHLIGHT_ANON_WRAPPER_TAG}[${HIGHLIGHT_ANON_ATTR}="1"] {\n  display: inline;\n}\n` +
        `::highlight(${HIGHLIGHT_NAME}) {\n  background-color: rgba(0, 113, 227, 0.20);\n  color: inherit;\n}\n` +
        `@media (prefers-color-scheme: dark) {\n  ::highlight(${HIGHLIGHT_NAME}) {\n` +
        "    background-color: rgba(41, 151, 255, 0.24);\n    color: inherit;\n  }\n}";
      const styleEl = d.getElementById?.(HIGHLIGHT_STYLE_ID) || null;
      if (isConnectedEl(styleEl)) {
        if (styleEl.textContent !== cssText) withInternalHighlightDomMutation(() => { styleEl.textContent = cssText; });
        return true;
      }
      const target = d.head || d.documentElement;
      if (typeof target?.appendChild !== "function") return false;
      withInternalHighlightDomMutation(() => {
        target.appendChild(Object.assign(d.createElement("style"), { id: HIGHLIGHT_STYLE_ID, type: "text/css", textContent: cssText }));
      });
      return true;
    }, false, "highlight_style");
  }

  const hasCssHighlightApi = () => Boolean(typeof CSS !== "undefined" && CSS?.highlights && typeof window?.Highlight === "function");

  const NORMALIZED_TEXT_MAP_OBSERVER_ID = "normalized_text_map";
  const NORMALIZED_TEXT_MAP_ATTR_FILTER = [
    "hidden",
    "aria-hidden",
    "aria-expanded",
    "open",
    "data-ielts-wb-clutter",
    "data-state",
    "style",
    "class",
  ];
  const RE_LAYOUT_STYLE_PROP = /(?:^|[;\s])(?:display|visibility)\s*:/i;
  let normalizedTextMapCache = null;
  let highlightDomVersion = 0;
  let lastRenderedHighlightState = null;

  function isLeafElement(el) {
    const kids = el?.childNodes;
    if (!kids || !kids.length) return true;
    for (let i = 0; i < kids.length; i += 1) {
      if (kids[i]?.nodeType === 1) return false;
    }
    return true;
  }

  function normalizeVisibilityState(rawVis) {
    if (rawVis === "hidden" || rawVis === "collapse") return "hidden";
    if (rawVis === "visible") return "visible";
    return "";
  }

  function matchesCachedElementLayoutState(el, cachedState) {
    if (!el || !cachedState) return false;
    if (hasHiddenDomAttr(el, true)) return false;
    const tag = upperTag(el);
    if (!tag || HIGHLIGHT_SKIPPED_TAGS.has(tag)) return false;
    if (el.style?.display === "none") return cachedState.displayNone === true;
    const cs = safeComputedStyle(el, true);
    const displayNone = cs?.display === "none";
    if (displayNone !== cachedState.displayNone) return false;
    if (displayNone) return true;
    const vis = normalizeVisibilityState(el.style?.visibility || cs?.visibility || "");
    if (vis !== cachedState.vis) return false;
    const isBlock = HIGHLIGHT_BLOCK_TAGS.has(tag) || Boolean(cs && HIGHLIGHT_BLOCK_DISPLAYS.has(cs.display));
    return isBlock === cachedState.isBlock;
  }

  function doesNodeIntersectActiveHighlights(node) {
    if (!node || !activeHighlightRanges.length) return false;
    const isTextNode = node.nodeType === 3;
    const nodeLen = isTextNode ? String(node.nodeValue || "").length : (node.childNodes?.length || 0);
    for (let i = 0; i < activeHighlightRanges.length; i += 1) {
      const range = activeHighlightRanges[i]?.range;
      if (!range) continue;
      if (range.startContainer === node || range.endContainer === node || range.commonAncestorContainer === node) return true;
      if (isTextNode && range.startContainer === range.endContainer && range.startContainer?.nodeType === 3) continue;
      if (typeof range.intersectsNode === "function") {
        if (tryRun(() => range.intersectsNode(node), true)) return true;
        continue;
      }
      const c0 = comparePointToRange(range, node, 0);
      const c1 = nodeLen > 0 ? comparePointToRange(range, node, nodeLen) : c0;
      if (c0 === 0 || c1 === 0 || (c0 !== null && c1 !== null && c0 < 0 && c1 > 0)) return true;
      if ((c0 === null || c1 === null) && !isRangeUsable(range)) return true;
    }
    return false;
  }

  function findNearestCachedBlockContainer(tn, cached, body) {
    let cur = tn?.parentElement || tn?.parentNode;
    while (cur && cur !== body && cur.nodeType === 1) {
      const st = cached?.elementStates?.get(cur);
      if (st ? st.isBlock : HIGHLIGHT_BLOCK_TAGS.has(upperTag(cur))) return cur;
      cur = cur.parentElement || cur.parentNode;
    }
    return null;
  }

  function canTextNodeOrBlockMatchNeedles(tn, needles, cached, body) {
    const nodeText = cleanHighlightText(tn?.nodeValue || "");
    const blockEl = findNearestCachedBlockContainer(tn, cached, body);
    const blockText = blockEl ? cleanHighlightText(blockEl.textContent || "") : nodeText;
    if (!nodeText && !blockText) return false;
    for (let i = 0; i < needles.length; i += 1) {
      const needle = needles[i];
      if (blockText && indexOfExactOrCI(blockText, needle) >= 0) return true;
      if (nodeText.length >= 2 && indexOfExactOrCI(needle, nodeText) >= 0) return true;
    }
    return false;
  }

  function processNormalizedTextMapMutations(records) {
    const cached = normalizedTextMapCache;
    if (!cached || !Array.isArray(records) || !records.length) return "invalidate";
    const d = doc();
    const docEl = d?.documentElement;
    const body = d?.body;
    let charDataNodes = null;
    for (let i = 0; i < records.length; i += 1) {
      const r = records[i];
      if (!r) continue;
      if (r.type === "characterData") {
        if (r.target?.nodeType === 3) {
          if (!charDataNodes) charDataNodes = [];
          charDataNodes.push(r.target);
        }
        continue;
      }
      if (r.type !== "attributes") return "invalidate";
      const attr = r.attributeName;
      if (!attr) return "invalidate";
      if (attr === "style") {
        const target = r.target;
        const curStyle = typeof target?.getAttribute === "function" ? target.getAttribute("style") : null;
        if (curStyle && RE_LAYOUT_STYLE_PROP.test(curStyle)) return "invalidate";
        if (typeof r.oldValue === "string") {
          if (RE_LAYOUT_STYLE_PROP.test(r.oldValue)) return "invalidate";
          continue;
        }
        const snap = cached.elementStates?.get(target);
        if (!snap || !matchesCachedElementLayoutState(target, snap)) return "invalidate";
        continue;
      }
      if (attr === "class") {
        const target = r.target;
        if (!target || target === docEl || target === body || target === cached.root || target === cached.body) {
          return "invalidate";
        }
        if (!isLeafElement(target)) return "invalidate";
        const snap = cached.elementStates?.get(target);
        if (!snap || !matchesCachedElementLayoutState(target, snap)) return "invalidate";
        continue;
      }
      return "invalidate";
    }
    if (!charDataNodes || !charDataNodes.length) return "noop";
    const segmentByNode = cached.segmentByNode;
    if (!segmentByNode) return "invalidate";
    let visibleDirty = null;
    for (let i = 0; i < charDataNodes.length; i += 1) {
      const tn = charDataNodes[i];
      if (!segmentByNode.has(tn)) continue;
      cached.dirtyTextNodes.add(tn);
      if (!visibleDirty) visibleDirty = new Set();
      visibleDirty.add(tn);
    }
    if (!visibleDirty || !visibleDirty.size) return "noop";
    for (const tn of visibleDirty) {
      if (doesNodeIntersectActiveHighlights(tn)) {
        highlightDomVersion += 1;
        lastRenderedHighlightState = null;
        return "active_changed";
      }
    }
    if (hasSavedHighlightsForCurrentPage()) {
      const saved = loadHighlightsFromStorage();
      if (saved.length) {
        const activeIds = activeHighlightRanges.length
          ? new Set(activeHighlightRanges.map((e) => e?.id).filter(Boolean))
          : null;
        const needles = [];
        for (let i = 0; i < saved.length; i += 1) {
          const it = saved[i];
          if (!it || (activeIds && activeIds.has(it.id))) continue;
          const cleanNeedle = typeof it.text === "string" ? cleanHighlightText(it.text) : "";
          if (cleanNeedle) needles.push(cleanNeedle);
        }
        if (needles.length) {
          for (const tn of visibleDirty) {
            if (canTextNodeOrBlockMatchNeedles(tn, needles, cached, body)) {
              highlightDomVersion += 1;
              break;
            }
          }
        }
      }
    }
    return "dirty";
  }

  function invalidateNormalizedTextMapCache() {
    highlightDomVersion += 1;
    const hadCache = Boolean(normalizedTextMapCache);
    normalizedTextMapCache = null;
    if (hadCache || containerObserverEntries.has(NORMALIZED_TEXT_MAP_OBSERVER_ID)) {
      unsubscribeObserver(containerObserverEntries, NORMALIZED_TEXT_MAP_OBSERVER_ID);
    }
  }

  function isNormalizedTextMapCacheFresh() {
    const d = doc();
    const body = d?.body;
    const root = d?.documentElement || body;
    if (typeof MutationObserver !== "function" || !body || !root || !normalizedTextMapCache) return false;
    if (sharedMutationObserver && typeof sharedMutationObserver.takeRecords === "function") {
      const pending = tryRun(() => sharedMutationObserver.takeRecords(), null);
      if (Array.isArray(pending) && pending.length) dispatchSharedMutations(pending);
    }
    const cached = normalizedTextMapCache;
    if (!cached) return false;
    const kids = body.childNodes;
    const childCount = kids?.length || 0;
    const fresh = cached.root === root && cached.body === body && cached.childCount === childCount &&
      cached.firstChild === (childCount ? kids[0] : null) &&
      cached.lastChild === (childCount ? kids[childCount - 1] : null) &&
      containerObserverEntries.has(NORMALIZED_TEXT_MAP_OBSERVER_ID);
    if (!fresh) invalidateNormalizedTextMapCache();
    return fresh;
  }

  function normalizeTextNodeSegment(tn) {
    const val = String(tn?.nodeValue || "");
    const chars = [];
    const offsets = [];
    let prevWs = false;
    for (let i = 0; i < val.length; i += 1) {
      const c = val.charCodeAt(i);
      if (c === 0x200b || c === 0x200c || c === 0x200d || c === 0xfeff || c === 0x00ad) continue;
      const isWs = c <= 32 || c === 160 || (c >= 0x1680 && RE_WS_CHAR.test(val[i]));
      if (!isWs || !prevWs) {
        chars.push(isWs ? " " : val[i]);
        offsets.push(i);
        prevWs = isWs;
      }
    }
    return {
      text: chars.join(""),
      offsets,
      startsWithSpace: chars.length > 0 && chars[0] === " ",
      endsWithSpace: chars.length > 0 && chars[chars.length - 1] === " ",
    };
  }

  function materializeNormalizedTextMap(segments, mixedBlockParents) {
    const textParts = [];
    const nodes = [];
    const offsets = [];
    const realIndices = [];
    let prevWasSpace = true;
    let cursor = 0;
    for (let i = 0; i < segments.length; i += 1) {
      const seg = segments[i];
      if (!seg.node) {
        if (!prevWasSpace) {
          textParts.push(" ");
          nodes.push(null);
          offsets.push(-1);
          cursor += 1;
          prevWasSpace = true;
        }
        continue;
      }
      const len = seg.offsets.length;
      if (!len) continue;
      const startOff = prevWasSpace && seg.startsWithSpace ? 1 : 0;
      if (startOff >= len) continue;
      textParts.push(startOff ? seg.text.slice(1) : seg.text);
      const node = seg.node;
      const segOffsets = seg.offsets;
      for (let k = startOff; k < len; k += 1) {
        realIndices.push(cursor);
        nodes.push(node);
        offsets.push(segOffsets[k]);
        cursor += 1;
      }
      prevWasSpace = seg.endsWithSpace;
    }
    let text = textParts.join("");
    while (text.length && text.charCodeAt(text.length - 1) === 32) {
      const lastIdx = text.length - 1;
      if (realIndices.length && realIndices[realIndices.length - 1] === lastIdx) realIndices.pop();
      nodes.pop();
      offsets.pop();
      text = text.slice(0, lastIdx);
    }
    return { text, nodes, offsets, realIndices, mixedBlockParents };
  }

  function patchNormalizedTextMapCache(cached) {
    if (!cached?.dirtyTextNodes?.size) return cached?.map;
    let changed = false;
    for (const tn of cached.dirtyTextNodes) {
      const seg = cached.segmentByNode?.get(tn);
      if (!seg) continue;
      const next = normalizeTextNodeSegment(tn);
      let segChanged = next.text !== seg.text || next.offsets.length !== seg.offsets.length;
      if (!segChanged) {
        for (let i = 0; i < next.offsets.length; i += 1) {
          if (next.offsets[i] !== seg.offsets[i]) {
            segChanged = true;
            break;
          }
        }
      }
      if (segChanged) {
        seg.text = next.text;
        seg.offsets = next.offsets;
        seg.startsWithSpace = next.startsWithSpace;
        seg.endsWithSpace = next.endsWithSpace;
        changed = true;
      }
    }
    cached.dirtyTextNodes.clear();
    if (changed) {
      cached.map = materializeNormalizedTextMap(cached.segments, cached.mixedBlockParents);
    }
    return cached.map;
  }

  function buildNormalizedTextMap(elementStates, segmentOut) {
    const empty = { text: "", nodes: [], offsets: [], realIndices: [], mixedBlockParents: null };
    return tryRun(() => {
      const body = doc()?.body;
      if (!body?.childNodes?.length) return empty;
      const segments = [];
      const segmentByNode = segmentOut ? new Map() : null;
      const mixedBlockParents = new Set();
      let prevWasSpace = true;
      const recordVirtualSpace = () => {
        if (segments.length && segments[segments.length - 1].node !== null) {
          segments.push({ node: null });
        }
        prevWasSpace = true;
      };
      const recordTextNode = (tn, hiddenVis) => {
        if (hiddenVis) return;
        const norm = normalizeTextNodeSegment(tn);
        const seg = {
          node: tn,
          text: norm.text,
          offsets: norm.offsets,
          startsWithSpace: norm.startsWithSpace,
          endsWithSpace: norm.endsWithSpace,
        };
        segments.push(seg);
        segmentByNode?.set(tn, seg);
        if (norm.offsets.length && !(prevWasSpace && norm.offsets.length === 1 && norm.startsWithSpace)) {
          prevWasSpace = norm.endsWithSpace;
        }
      };
      const stack = [{ node: body, childIdx: 0, isBlock: false, hiddenVis: false, hasBlockChild: false }];
      while (stack.length) {
        const frame = stack[stack.length - 1], cur = frame.node;
        if (frame.childIdx === 0 && cur !== body) {
          const tag = upperTag(cur);
          if (!tag || tag === "BR" || HIGHLIGHT_SKIPPED_TAGS.has(tag) || hasHiddenDomAttr(cur, true)) {
            if (tag === "BR") recordVirtualSpace();
            stack.pop();
            continue;
          }
          if (cur.style?.display === "none") {
            elementStates?.set(cur, { displayNone: true, vis: "", isBlock: false });
            stack.pop();
            continue;
          }
          if (tag === HIGHLIGHT_ANON_WRAPPER_TAG_UPPER || cur.getAttribute?.(HIGHLIGHT_ANON_ATTR) === "1") {
            if (!cur.childNodes?.length) {
              stack.pop();
              continue;
            }
          } else {
            if (!cur.childNodes?.length && prevWasSpace) {
              if (HIGHLIGHT_BLOCK_TAGS.has(tag)) recordVirtualSpace();
              stack.pop();
              continue;
            }
            const cs = safeComputedStyle(cur, true);
            if (cs?.display === "none") {
              elementStates?.set(cur, { displayNone: true, vis: "", isBlock: false });
              stack.pop();
              continue;
            }
            const vis = normalizeVisibilityState(cur.style?.visibility || cs?.visibility || "");
            if (vis === "hidden") frame.hiddenVis = true;
            else if (vis === "visible") frame.hiddenVis = false;
            frame.isBlock = HIGHLIGHT_BLOCK_TAGS.has(tag) || Boolean(cs && HIGHLIGHT_BLOCK_DISPLAYS.has(cs.display));
            elementStates?.set(cur, { displayNone: false, vis, isBlock: frame.isBlock });
            const createsBlockBox = cs?.display ? HIGHLIGHT_BLOCK_DISPLAYS.has(cs.display) : HIGHLIGHT_BLOCK_TAGS.has(tag);
            if (createsBlockBox && stack.length >= 2) stack[stack.length - 2].hasBlockChild = true;
            if (frame.isBlock) recordVirtualSpace();
          }
        }
        const kids = cur.childNodes;
        let pushed = false;
        while (kids && frame.childIdx < kids.length) {
          const nextChild = kids[frame.childIdx++];
          if (!nextChild) continue;
          if (nextChild.nodeType === 3) { recordTextNode(nextChild, frame.hiddenVis); continue; }
          if (nextChild.nodeType !== 1) continue;
          stack.push({ node: nextChild, childIdx: 0, isBlock: false, hiddenVis: frame.hiddenVis, hasBlockChild: false });
          pushed = true; break;
        }
        if (!pushed) {
          if (frame.hasBlockChild) mixedBlockParents.add(cur);
          if (frame.isBlock) recordVirtualSpace();
          stack.pop();
        }
      }
      if (segmentOut) {
        segmentOut.segments = segments;
        segmentOut.segmentByNode = segmentByNode;
        segmentOut.mixedBlockParents = mixedBlockParents;
      }
      return materializeNormalizedTextMap(segments, mixedBlockParents);
    }, empty, "highlight_text_map");
  }

  function getNormalizedTextMap() {
    const d = doc();
    const body = d?.body;
    const root = d?.documentElement || body;
    if (typeof MutationObserver !== "function" || !body || !root) {
      if (normalizedTextMapCache) invalidateNormalizedTextMapCache();
      return buildNormalizedTextMap();
    }
    if (isNormalizedTextMapCacheFresh()) {
      return normalizedTextMapCache.dirtyTextNodes?.size
        ? patchNormalizedTextMapCache(normalizedTextMapCache)
        : normalizedTextMapCache.map;
    }
    if (normalizedTextMapCache) invalidateNormalizedTextMapCache();
    const elementStates = typeof WeakMap === "function" ? new WeakMap() : null;
    const segmentOut = { segments: [], segmentByNode: new Map(), mixedBlockParents: null };
    const map = buildNormalizedTextMap(elementStates, segmentOut);
    const targets = new Set([root]);
    if (root !== body && (typeof root.contains !== "function" || !root.contains(body))) {
      targets.add(body);
    }
    containerObserverEntries.set(NORMALIZED_TEXT_MAP_OBSERVER_ID, {
      elements: targets,
      options: {
        childList: true,
        characterData: true,
        attributes: true,
        attributeFilter: NORMALIZED_TEXT_MAP_ATTR_FILTER,
        attributeOldValue: true,
        subtree: true,
      },
      callback: (records) => {
        if (isApplyingInternalAnonWrap) return;
        const outcome = processNormalizedTextMapMutations(records);
        if (outcome === "invalidate") invalidateNormalizedTextMapCache();
        if (activeHighlightRanges.length && (outcome === "active_changed" || activeHighlightRanges.some((e) => !isRangeUsable(e?.range)))) {
          schedulePostActionHighlightVerify(60);
        }
      },
    });
    if (syncSharedMutationObserver()) {
      const kids = body.childNodes;
      const childCount = kids?.length || 0;
      normalizedTextMapCache = {
        map,
        root,
        body,
        childCount,
        firstChild: childCount ? kids[0] : null,
        lastChild: childCount ? kids[childCount - 1] : null,
        elementStates,
        segments: segmentOut.segments,
        segmentByNode: segmentOut.segmentByNode,
        mixedBlockParents: segmentOut.mixedBlockParents,
        dirtyTextNodes: new Set(),
      };
    } else {
      containerObserverEntries.delete(NORMALIZED_TEXT_MAP_OBSERVER_ID);
    }
    return map;
  }

  function findBestTextMatchIndex(haystack, needle, prefix, suffix, preferredOcc) {
    const cleanNeedle = cleanHighlightText(needle);
    if (!haystack || !cleanNeedle) return -1;
    let candidates = findAllPositions(haystack, cleanNeedle);
    const ci = !candidates.length;
    if (ci) candidates = findAllPositions(haystack.toLowerCase(), cleanNeedle.toLowerCase());
    if (candidates.length <= 1) return candidates[0] ?? -1;
    const cmpHay = ci ? haystack.toLowerCase() : haystack;
    const normAff = (raw, isPref) => { const s = normalizeHighlightRaw(raw || "").replace(isPref ? /^ +/ : / +$/, ""); return ci ? s.toLowerCase() : s; };
    const pref = normAff(prefix, true), suff = normAff(suffix, false);
    const hasPrefOcc = typeof preferredOcc === "number" && Number.isFinite(preferredOcc) && preferredOcc >= 0;
    const scoreAffix = (actual, expected, rev) => {
      let sc = 0;
      for (let k = 0, len = Math.min(expected.length, actual.length); k < len; k += 1) {
        if ((rev ? actual[actual.length - 1 - k] : actual[k]) !== (rev ? expected[expected.length - 1 - k] : expected[k])) break;
        sc += 2;
      }
      return sc;
    };
    let bestIdx = candidates[0], bestCandPos = 0, bestScore = -1;
    candidates.forEach((start, c) => {
      const end = start + cleanNeedle.length;
      const score = (pref ? scoreAffix(cmpHay.slice(Math.max(0, start - pref.length), start), pref, true) : start === 0 ? 1 : 0) +
        (suff ? scoreAffix(cmpHay.slice(end, Math.min(cmpHay.length, end + suff.length)), suff, false) : end === cmpHay.length ? 1 : 0);
      if (score > bestScore || (score === bestScore && hasPrefOcc && Math.abs(c - preferredOcc) < Math.abs(bestCandPos - preferredOcc))) {
        bestScore = score; bestIdx = start; bestCandPos = c;
      }
    });
    return bestIdx;
  }

  function trimIntervalInMap(textMap, rawStart, rawEnd) {
    if (!textMap?.text) return null;
    let start = Math.max(0, rawStart), end = Math.min(textMap.text.length, rawEnd);
    while (start < end && (textMap.nodes[start] === null || RE_WS_CHAR.test(textMap.text[start]))) start += 1;
    while (end > start && (textMap.nodes[end - 1] === null || RE_WS_CHAR.test(textMap.text[end - 1]))) end -= 1;
    return start < end ? { start, end } : null;
  }

  const snapAndTrimInMap = (textMap, rawStart, rawEnd) => {
    const s = snapSelectionRange(textMap.text, rawStart, rawEnd);
    const ok = s && s.start >= 0 && s.end > s.start && s.end <= textMap.text.length;
    return trimIntervalInMap(textMap, ok ? s.start : rawStart, ok ? s.end : rawEnd);
  };

  function comparePointToRange(range, node, offset) {
    if (!range || !node) return null;
    if (typeof range.comparePoint === "function") return tryRun(() => range.comparePoint(node, offset), null);
    const d = doc();
    if (typeof d?.createRange === "function" && typeof range.compareBoundaryPoints === "function" && typeof Range !== "undefined") {
      return tryRun(() => {
        const pt = d.createRange();
        pt.setStart(node, offset);
        pt.setEnd(node, offset);
        return pt.compareBoundaryPoints(Range.START_TO_START, range) < 0 ? -1
          : pt.compareBoundaryPoints(Range.END_TO_END, range) > 0 ? 1 : 0;
      }, null);
    }
    return range.startContainer === node && range.endContainer === node
      ? (offset < range.startOffset ? -1 : offset > range.endOffset ? 1 : 0) : null;
  }

  function projectDomRangeToTextMap(range, textMap) {
    const real = textMap?.realIndices;
    if (!range || range.collapsed || !real?.length) return null;
    const bsearch = (loStart, offDelta, cmpPred) => {
      let lo = loStart;
      let hi = real.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        const cmp = comparePointToRange(range, textMap.nodes[real[mid]], textMap.offsets[real[mid]] + offDelta);
        if (cmp === null) return -1;
        if (cmpPred(cmp)) lo = mid + 1;
        else hi = mid;
      }
      return lo;
    };
    const firstPos = bsearch(0, 0, (c) => c < 0);
    if (firstPos < 0 || firstPos >= real.length) return null;
    const firstEndCmp = comparePointToRange(range, textMap.nodes[real[firstPos]], textMap.offsets[real[firstPos]] + 1);
    if (firstEndCmp === null || firstEndCmp > 0) return null;
    const lastPos = bsearch(firstPos, 1, (c) => c <= 0) - 1;
    return lastPos >= firstPos ? trimIntervalInMap(textMap, real[firstPos], real[lastPos] + 1) : null;
  }

  const resolveSelectionIntervalInMap = (range, textMap) => {
    const proj = projectDomRangeToTextMap(range, textMap);
    return proj ? snapAndTrimInMap(textMap, proj.start, proj.end) : null;
  };

  function buildHighlightItemFromMap(textMap, startIdx, endIdx, reuseId) {
    const t = trimIntervalInMap(textMap, startIdx, endIdx);
    const text = t ? textMap.text.slice(t.start, t.end) : "";
    if (!text) return null;
    let occ = 0;
    for (let pos = textMap.text.indexOf(text, 0); pos !== -1 && pos < t.start; pos = textMap.text.indexOf(text, pos + 1)) occ += 1;
    return {
      id: reuseId || newHighlightId(), text, occ,
      prefix: textMap.text.slice(Math.max(0, t.start - HIGHLIGHT_CONTEXT_WINDOW_CHARS), t.start),
      suffix: textMap.text.slice(t.end, Math.min(textMap.text.length, t.end + HIGHLIGHT_CONTEXT_WINDOW_CHARS)),
    };
  }

  function createLiveRangeFromMap(textMap, startIdx, endIdx) {
    const d = doc();
    if (!textMap?.nodes || typeof d?.createRange !== "function") return null;
    let s = Math.max(0, startIdx);
    let e = Math.min(textMap.nodes.length, endIdx);
    while (s < e && !textMap.nodes[s]) s += 1;
    while (e > s && !textMap.nodes[e - 1]) e -= 1;
    if (s >= e) return null;
    return tryRun(() => {
      const startNode = textMap.nodes[s];
      const endNode = textMap.nodes[e - 1];
      if (!startNode || !endNode || startNode.isConnected === false || endNode.isConnected === false) return null;
      const range = d.createRange();
      range.setStart(startNode, textMap.offsets[s]);
      range.setEnd(endNode, Math.min(textMap.offsets[e - 1] + 1, String(endNode.nodeValue || "").length));
      return range.collapsed ? null : range;
    }, null);
  }

  function ensureParentSafeForAnonWrappers(parent) {
    if (!parent || parent.__ieltsWbAnonSafe) return;
    tryRun(() => {
      parent.__ieltsWbAnonSafe = true;
      const origRemove = parent.removeChild;
      if (typeof origRemove === "function") {
        parent.removeChild = function (child) {
          const p = child?.parentNode;
          if (p && p !== this && p.parentNode === this && p.getAttribute?.(HIGHLIGHT_ANON_ATTR) === "1") {
            return origRemove.call(this, p);
          }
          return origRemove.apply(this, arguments);
        };
      }
      const origInsert = parent.insertBefore;
      if (typeof origInsert === "function") {
        parent.insertBefore = function (newNode, refNode) {
          const p = refNode?.parentNode;
          if (p && p !== this && p.parentNode === this && p.getAttribute?.(HIGHLIGHT_ANON_ATTR) === "1") {
            return origInsert.call(this, newNode, p);
          }
          return origInsert.apply(this, arguments);
        };
      }
    });
  }

  // WebKit skips painting ::highlight() on RenderText nodes directly parented by an anonymous
  // RenderBlockFlow (created when a container mixes block children with bare Text children, e.g.
  // Koolearn's .style_read-page__). Wrapping touched bare Text nodes in an inline custom element
  // gives RenderText a real DOM Element parent with zero layout delta and full React reconciliation safety.
  function wrapAnonBareTextNodesForIntervals(intervals, textMap) {
    const mixedParents = textMap?.mixedBlockParents;
    const d = doc();
    if (!mixedParents?.size || !intervals?.length || typeof d?.createElement !== "function") return 0;
    const toWrap = [];
    const seen = new Set();
    for (const iv of intervals) {
      if (!iv || !(iv.end > iv.start)) continue;
      const hi = Math.min(textMap.nodes.length, iv.end);
      for (let i = Math.max(0, iv.start); i < hi; i += 1) {
        const tn = textMap.nodes[i];
        if (!tn || tn.nodeType !== 3 || seen.has(tn)) continue;
        seen.add(tn);
        const parent = tn.parentElement || tn.parentNode;
        if (parent && parent.nodeType === 1 && mixedParents.has(parent) &&
            upperTag(parent) !== HIGHLIGHT_ANON_WRAPPER_TAG_UPPER &&
            parent.getAttribute?.(HIGHLIGHT_ANON_ATTR) !== "1" &&
            typeof parent.replaceChild === "function") {
          toWrap.push([tn, parent]);
        }
      }
    }
    if (!toWrap.length) return 0;
    const savedSel = tryRun(() => {
      const active = getActiveSelectionRange(d);
      return active ? {
        sel: active.sel,
        sN: active.range.startContainer, sO: active.range.startOffset,
        eN: active.range.endContainer, eO: active.range.endOffset,
      } : null;
    }, null);
    const snapRange = lastActiveSelectionSnapshot?.range;
    const savedSnap = snapRange ? {
      r: snapRange,
      sN: snapRange.startContainer, sO: snapRange.startOffset,
      eN: snapRange.endContainer, eO: snapRange.endOffset,
    } : null;

    const wrappedCount = withInternalHighlightDomMutation(() => {
      let count = 0;
      for (const [tn, parent] of toWrap) {
        if (tn.parentNode !== parent) continue;
        tryRun(() => {
          ensureParentSafeForAnonWrappers(parent);
          const wrapper = d.createElement(HIGHLIGHT_ANON_WRAPPER_TAG);
          wrapper.setAttribute?.(HIGHLIGHT_ANON_ATTR, "1");
          parent.replaceChild(wrapper, tn);
          wrapper.appendChild(tn);
          count += 1;
          if (normalizedTextMapCache && parent === normalizedTextMapCache.body) {
            const kids = parent.childNodes;
            const len = kids?.length || 0;
            normalizedTextMapCache.childCount = len;
            normalizedTextMapCache.firstChild = len ? kids[0] : null;
            normalizedTextMapCache.lastChild = len ? kids[len - 1] : null;
          }
        });
      }
      return count;
    });

    if (wrappedCount > 0) {
      if (savedSnap) tryRun(() => { savedSnap.r.setStart(savedSnap.sN, savedSnap.sO); savedSnap.r.setEnd(savedSnap.eN, savedSnap.eO); });
      if (savedSel && typeof d?.createRange === "function") tryRun(() => {
        const nr = d.createRange();
        nr.setStart(savedSel.sN, savedSel.sO);
        nr.setEnd(savedSel.eN, savedSel.eO);
        savedSel.sel.removeAllRanges?.();
        savedSel.sel.addRange?.(nr);
      });
    }
    return wrappedCount;
  }

  function resolveSavedHighlightsInMap(saved, textMap) {
    const resolved = [];
    const unresolved = [];
    if (!saved?.length) return { resolved, unresolved };
    if (!textMap?.text) return { resolved, unresolved: saved.slice() };
    for (const item of saved) {
      const cleanNeedle = typeof item?.text === "string" ? cleanHighlightText(item.text) : "";
      if (!cleanNeedle) continue;
      const idx = findBestTextMatchIndex(textMap.text, cleanNeedle, item.prefix, item.suffix, item.occ);
      const t = idx >= 0 ? trimIntervalInMap(textMap, idx, idx + cleanNeedle.length) : null;
      if (t) resolved.push({ item, id: item.id, start: t.start, end: t.end });
      else unresolved.push(item);
    }
    return { resolved, unresolved };
  }

  function mergeIntervals(intervals) {
    const sorted = asArr(intervals).filter((iv) => iv && iv.end > iv.start)
      .map(({ start, end }) => ({ start, end })).sort((a, b) => a.start - b.start || a.end - b.end);
    const merged = sorted.length ? [sorted[0]] : [];
    for (let i = 1; i < sorted.length; i += 1) {
      const prev = merged[merged.length - 1];
      if (sorted[i].start <= prev.end) prev.end = Math.max(prev.end, sorted[i].end);
      else merged.push(sorted[i]);
    }
    return merged;
  }

  const isRangeUsable = (r) =>
    Boolean(r && !r.collapsed && r.startContainer?.isConnected !== false && r.endContainer?.isConnected !== false);

  function applyHighlightRangesToCSS(ranges) {
    return tryRun(() => {
      if (!hasCssHighlightApi()) return { supported: false, applied: 0 };
      let applied = 0;
      let hl = null;
      if (ranges?.length) {
        ensureHighlightStyleInjected();
        hl = new window.Highlight();
        for (const r of ranges) {
          if (isRangeUsable(r)) tryRun(() => {
            hl.add(r);
            applied += 1;
          });
        }
      }
      if (applied && hl) CSS.highlights.set(HIGHLIGHT_NAME, hl);
      else CSS.highlights.delete(HIGHLIGHT_NAME);
      return { supported: true, applied };
    }, { supported: hasCssHighlightApi(), applied: 0 }, "highlight_css_apply");
  }

  const computeHighlightsSignature = (items) => {
    const arr = asArr(items);
    if (!arr.length) return "";
    let out = String(arr.length);
    for (let i = 0; i < arr.length; i += 1) {
      const it = arr[i];
      out += `\u001E${it?.id || ""}\u001F${it?.text || ""}\u001F${it?.prefix || ""}\u001F${it?.suffix || ""}\u001F${it?.occ ?? ""}`;
    }
    return out;
  };

  const clearRenderedHighlights = () => {
    activeHighlightRanges = [];
    activeHighlightIntervalsCache = null;
    lastRenderedHighlightState = null;
    return applyHighlightRangesToCSS([]);
  };

  function renderHighlights(precomputedTextMap, preloadedSaved) {
    const saved = Array.isArray(preloadedSaved) ? preloadedSaved : loadHighlightsFromStorage();
    if (!saved.length) return { savedCount: 0, renderedCount: 0, cssSupported: clearRenderedHighlights().supported, cssApplied: 0 };
    const textMap = precomputedTextMap || getNormalizedTextMap();
    const renderDomVersion = highlightDomVersion;
    const { resolved } = resolveSavedHighlightsInMap(saved, textMap);
    if (hasCssHighlightApi() && resolved.length) wrapAnonBareTextNodesForIntervals(resolved, textMap);
    activeHighlightRanges = [];
    for (const e of resolved) {
      const range = createLiveRangeFromMap(textMap, e.start, e.end);
      if (range) activeHighlightRanges.push({ id: e.id, range, start: e.start, end: e.end });
    }
    const storageKey = getHighlightStorageKey();
    const signature = computeHighlightsSignature(saved);
    activeHighlightIntervalsCache = {
      textMap,
      storageKey,
      signature,
      merged: mergeIntervals(resolved),
    };
    lastRenderedHighlightState = {
      domVersion: renderDomVersion,
      storageKey,
      signature,
    };
    const cssRes = applyHighlightRangesToCSS(activeHighlightRanges.map((e) => e.range));
    return {
      savedCount: saved.length, renderedCount: activeHighlightRanges.length,
      cssSupported: cssRes.supported, cssApplied: cssRes.applied,
    };
  }

  function ensureRenderedHighlightsConnected(precomputedTextMap, preloadedSaved) {
    const saved = Array.isArray(preloadedSaved) ? preloadedSaved : loadHighlightsFromStorage();
    if (!saved.length) {
      if (activeHighlightRanges.length || activeHighlightIntervalsCache || lastRenderedHighlightState) clearRenderedHighlights();
      return false;
    }
    const cacheFresh = !precomputedTextMap && isNormalizedTextMapCacheFresh();
    const storageKey = getHighlightStorageKey();
    const signature = computeHighlightsSignature(saved);
    const last = lastRenderedHighlightState;
    const renderStateChanged = !last ||
      last.domVersion !== highlightDomVersion ||
      last.storageKey !== storageKey ||
      last.signature !== signature;
    let needsReRender = false;
    if (!activeHighlightRanges.length) {
      needsReRender = renderStateChanged || (!cacheFresh && (!precomputedTextMap || !normalizedTextMapCache));
    } else {
      if (hasCssHighlightApi()) {
        tryRun(() => {
          if (!CSS.highlights.has(HIGHLIGHT_NAME)) needsReRender = true;
          else if (doc()?.getElementById && !doc().getElementById(HIGHLIGHT_STYLE_ID)) ensureHighlightStyleInjected();
        });
      }
      if (!needsReRender && activeHighlightRanges.some((e) => !isRangeUsable(e?.range))) needsReRender = true;
      if (!needsReRender && (!last || last.storageKey !== storageKey || last.signature !== signature)) needsReRender = true;
      if (!needsReRender && activeHighlightRanges.length < saved.length &&
          (renderStateChanged || (!cacheFresh && (!precomputedTextMap || !normalizedTextMapCache)))) {
        needsReRender = true;
      }
    }
    if (!needsReRender) return false;
    renderHighlights(precomputedTextMap, saved);
    return true;
  }

  const schedulePostActionHighlightVerify = (delayMs = 180) =>
    tryRun(() => setTimer("highlightPostAction", delayMs, () => { if (!isDocumentHidden()) ensureRenderedHighlightsConnected(); }));
  const clearSelectionSnapshot = () => { lastActiveSelectionSnapshot = null; };

  function captureSelectionSnapshotFromDOM(precomputedTextMap, explicitRange, explicitText) {
    return tryRun(() => {
      const active = explicitRange ? null : getActiveSelectionRange();
      const range = explicitRange || active?.range || null;
      const rawText = cleanHighlightText(explicitRange ? explicitText || "" : active?.sel.toString() || "");
      if (!range || range.collapsed) return null;
      const textMap = precomputedTextMap || getNormalizedTextMap();
      const iv = textMap.text ? resolveSelectionIntervalInMap(range, textMap) : null;
      const item = iv ? buildHighlightItemFromMap(textMap, iv.start, iv.end) : null;
      return (lastActiveSelectionSnapshot = {
        storageKey: getHighlightStorageKey(), range: typeof range.cloneRange === "function" ? range.cloneRange() : range,
        text: item ? item.text : rawText, prefix: item ? item.prefix : "",
        suffix: item ? item.suffix : "", occ: item ? item.occ : undefined, timestamp: Date.now(),
      });
    }, null, "highlight_snapshot");
  }

  function resolveFallbackPayloadIntervalInMap(fallbackPayload, textMap) {
    const needle = isObj(fallbackPayload) && textMap?.text
      ? cleanHighlightText(fallbackPayload.selected_text || fallbackPayload.selectedText || "") : "";
    if (!needle) return null;
    let prefix = "";
    let suffix = "";
    const ctx = cleanHighlightText(fallbackPayload.context_sentence || fallbackPayload.contextSentence || "");
    if (ctx && ctx.length >= needle.length) {
      const rS = Number(fallbackPayload.highlight_start);
      const rE = Number(fallbackPayload.highlight_end);
      const exact = Number.isFinite(rS) && Number.isFinite(rE) && rS >= 0 && rE > rS && rE <= ctx.length &&
        lower(cleanHighlightText(ctx.slice(rS, rE))) === lower(needle);
      const sIdx = exact ? rS : indexOfExactOrCI(ctx, needle);
      const eIdx = exact ? rE : (sIdx >= 0 ? sIdx + needle.length : -1);
      if (sIdx >= 0 && eIdx > sIdx) {
        prefix = ctx.slice(Math.max(0, sIdx - HIGHLIGHT_CONTEXT_WINDOW_CHARS), sIdx);
        suffix = ctx.slice(eIdx, Math.min(ctx.length, eIdx + HIGHLIGHT_CONTEXT_WINDOW_CHARS));
      }
    }
    const idx = findBestTextMatchIndex(textMap.text, needle, prefix, suffix);
    return idx >= 0 ? snapAndTrimInMap(textMap, idx, idx + needle.length) : null;
  }

  function resolveTargetSelectionInMap(textMap, fallbackPayload) {
    const fromIv = (source, iv) => (iv ? { source, start: iv.start, end: iv.end, text: textMap.text.slice(iv.start, iv.end) } : null);
    const noDom = (source, text) => ({ source, start: -1, end: -1, text });
    const hasDom = Boolean(textMap?.text);
    const active = !isCurrentSelectionEditable() ? getActiveSelectionRange() : null;
    const activeText = active ? cleanHighlightText(active.sel.toString()) : "";
    if (activeText) {
      if (!hasDom) return noDom("live_no_dom", activeText);
      const liveIv = resolveSelectionIntervalInMap(active.range, textMap);
      if (liveIv) return fromIv("live", liveIv);
      const idx = findBestTextMatchIndex(textMap.text, activeText, "", "");
      return idx >= 0 ? fromIv("live_text_fallback", snapAndTrimInMap(textMap, idx, idx + activeText.length)) : null;
    }
    const snap = lastActiveSelectionSnapshot;
    if (snap && snap.storageKey === getHighlightStorageKey()) {
      if (!hasDom) return snap.text ? noDom("snapshot_no_dom", snap.text) : null;
      const rangeIv = isRangeUsable(snap.range) ? resolveSelectionIntervalInMap(snap.range, textMap) : null;
      if (rangeIv) return fromIv("snapshot_range", rangeIv);
      const idx = snap.text ? findBestTextMatchIndex(textMap.text, snap.text, snap.prefix, snap.suffix, snap.occ) : -1;
      const iv = idx >= 0 ? trimIntervalInMap(textMap, idx, idx + snap.text.length) : null;
      if (iv) return fromIv("snapshot_text", iv);
    }
    if (!isObj(fallbackPayload)) return null;
    if (hasDom) return fromIv("swift_fallback", resolveFallbackPayloadIntervalInMap(fallbackPayload, textMap));
    const rawText = cleanHighlightText(fallbackPayload.selected_text || fallbackPayload.selectedText || "");
    return rawText ? noDom("swift_fallback_no_dom", rawText) : null;
  }

  const isSelectionFullyHighlighted = (precomputedTextMap, preloadedSaved, skipReconnect) => tryRun(() => {
    const saved = Array.isArray(preloadedSaved) ? preloadedSaved : loadHighlightsFromStorage();
    const active = saved.length ? getActiveSelectionRange() : null;
    if (!active) return false;
    const textMap = precomputedTextMap || getNormalizedTextMap();
    if (!skipReconnect) ensureRenderedHighlightsConnected(textMap, saved);
    const selIv = textMap?.text ? resolveSelectionIntervalInMap(active.range, textMap) : null;
    if (!selIv) return false;
    const cache = activeHighlightIntervalsCache;
    const storageKey = getHighlightStorageKey();
    const signature = computeHighlightsSignature(saved);
    let merged;
    if (cache && cache.textMap === textMap && cache.storageKey === storageKey && cache.signature === signature) {
      merged = cache.merged;
    } else {
      const { resolved } = resolveSavedHighlightsInMap(saved, textMap);
      merged = resolved.length ? mergeIntervals(resolved) : [];
    }
    if (!merged.length) return false;
    let hasRealChar = false;
    for (let i = selIv.start, mIdx = 0; i < selIv.end; i += 1) {
      if (textMap.nodes?.[i] === null) continue;
      hasRealChar = true;
      while (mIdx < merged.length && merged[mIdx].end <= i) mIdx += 1;
      if (mIdx >= merged.length || merged[mIdx].start > i) return false;
    }
    return hasRealChar;
  }, false);

  function recordContextHighlightAtPoint(clientX, clientY) {
    lastContextHighlightId = "";
    tryRun(() => {
      ensureRenderedHighlightsConnected();
      const d = doc();
      if (!activeHighlightRanges.length || typeof d?.caretRangeFromPoint !== "function" || typeof Range === "undefined") return;
      const caret = d.caretRangeFromPoint(clientX, clientY);
      const hit = caret && activeHighlightRanges.find((e) => tryRun(
        () => caret.compareBoundaryPoints(Range.START_TO_START, e.range) >= 0 &&
          caret.compareBoundaryPoints(Range.END_TO_END, e.range) <= 0,
        false
      ));
      if (hit) lastContextHighlightId = hit.id;
    });
  }

  function getPageHighlightState(precomputedTextMap) {
    const saved = loadHighlightsFromStorage();
    ensureRenderedHighlightsConnected(precomputedTextMap, saved);
    const fullyHl = isSelectionFullyHighlighted(precomputedTextMap, saved, true);
    return {
      count: saved.length, rendered_count: activeHighlightRanges.length,
      selection_is_fully_highlighted: fullyHl, selection_overlaps_highlight: fullyHl,
      context_highlight_active: Boolean(lastContextHighlightId),
    };
  }

  const clearSelectionAll = (clearDomRange) => {
    clearSelectionSnapshot();
    if (clearDomRange) tryRun(() => window.getSelection?.()?.removeAllRanges?.());
    clearSelectionNotification();
  };

  function finishHighlightAction(nextItems, action, verify, extra) {
    if (verify) schedulePostActionHighlightVerify();
    else if (action === "removed") clearTimer("highlightPostAction");
    clearSelectionAll(true);
    return { ok: true, action, ...extra, count: nextItems.length, rendered_count: activeHighlightRanges.length };
  }

  function highlightCurrentSelection(fallbackPayload, precomputedTextMap) {
    const fail = (reason, count, action = "none") => ({ ok: false, action, reason, count });
    try {
      if (getExpandedSelection() && isCurrentSelectionEditable() && !lastActiveSelectionSnapshot && !fallbackPayload) return fail("editable", loadHighlightsFromStorage().length);
      const textMap = precomputedTextMap || getNormalizedTextMap(), target = resolveTargetSelectionInMap(textMap, fallbackPayload), existing = loadHighlightsFromStorage();
      if (!target?.text) return fail(textMap.text ? "unmappable" : "no_selection", existing.length);
      if (target.text.length > MAX_HIGHLIGHT_SELECTION_CHARS) return fail("too_long", existing.length);
      let nextItems = existing.slice();
      const hasDomText = textMap.text.length > 0;
      if (hasDomText) {
        if (target.start < 0 || target.end <= target.start) return fail("unmappable", existing.length);
        const { resolved, unresolved } = resolveSavedHighlightsInMap(existing, textMap);
        const span = mergeIntervals(resolved.concat({ start: target.start, end: target.end })).find((iv) => iv.start <= target.start && iv.end >= target.end);
        const mergedItem = span ? buildHighlightItemFromMap(textMap, span.start, span.end) : null;
        if (!mergedItem) return fail("unmappable", existing.length);
        nextItems = unresolved.concat(resolved.filter((r) => r.end < span.start || r.start > span.end).map((r) => r.item), mergedItem);
        saveHighlightsToStorage(nextItems);
        const renderRes = renderHighlights(textMap);
        if (!activeHighlightRanges.some((e) => e?.id === mergedItem.id) || renderRes.renderedCount <= 0 || (renderRes.cssSupported && renderRes.cssApplied <= 0)) {
          saveHighlightsToStorage(existing); renderHighlights(textMap); return fail("render_failed", existing.length);
        }
      } else {
        if (!existing.some((it) => cleanHighlightText(it.text) === target.text && !it.prefix && !it.suffix)) {
          nextItems.push({ id: newHighlightId(), text: target.text, prefix: "", suffix: "" }); saveHighlightsToStorage(nextItems);
        }
        renderHighlights(textMap);
      }
      return finishHighlightAction(nextItems, "added", hasDomText);
    } catch (err) { recordBridgeError("highlight_add", err); return fail("exception", loadHighlightsFromStorage().length, "error"); }
  }

  function removeHighlightsInCurrentSelection(fallbackPayload, precomputedTextMap) {
    const fail = (reason, count, action = "none") => ({ ok: false, action, reason, removed: 0, count });
    try {
      const existing = loadHighlightsFromStorage();
      if (!existing.length) return fail("empty", 0);
      const textMap = precomputedTextMap || getNormalizedTextMap(), target = resolveTargetSelectionInMap(textMap, fallbackPayload);
      let nextItems = null, modified = false;
      const filterDrop = (pred) => existing.filter((it) => (!pred(it) ? true : ((modified = true), false)));
      if (target?.text && textMap.text.length > 0 && target.start >= 0 && target.end > target.start) {
        const { resolved, unresolved } = resolveSavedHighlightsInMap(existing, textMap);
        nextItems = unresolved.slice();
        for (const r of resolved) {
          if (r.end <= target.start || r.start >= target.end) nextItems.push(r.item);
          else {
            modified = true;
            const left = r.start < target.start ? buildHighlightItemFromMap(textMap, r.start, target.start) : null;
            const right = r.end > target.end ? buildHighlightItemFromMap(textMap, target.end, r.end) : null;
            if (left) nextItems.push(left);
            if (right) nextItems.push(right);
          }
        }
      } else if (target?.text) {
        const selLower = lower(target.text);
        nextItems = filterDrop((it) => { const hl = lower(cleanHighlightText(it.text)); return hl.includes(selLower) || selLower.includes(hl); });
      } else if (lastContextHighlightId) nextItems = filterDrop((it) => it.id === lastContextHighlightId);
      lastContextHighlightId = "";
      if (!modified || !nextItems) return fail("no_match", existing.length);
      saveHighlightsToStorage(nextItems); renderHighlights(textMap);
      return finishHighlightAction(nextItems, "removed", nextItems.length > 0, { removed: Math.max(1, existing.length - nextItems.length) });
    } catch (err) { recordBridgeError("highlight_remove", err); return fail("exception", loadHighlightsFromStorage().length, "error"); }
  }

  const clearPageHighlights = () => tryRun(() => {
    lastContextHighlightId = ""; clearTimer("highlightPostAction"); saveHighlightsToStorage([]); clearRenderedHighlights(); clearSelectionAll(false);
    return { ok: true, action: "cleared", count: 0 };
  }, { ok: false, action: "error", count: 0 }, "highlight_clear");

  const stopHighlightRestoreObserver = () => {
    clearTimers("highlightPostAction", "highlightRestore", "highlightRestoreStop");
    stopFlaggedSub("hlRestore", "highlight_restore");
  };

  function scheduleHighlightRestoreForCurrentPage() {
    stopHighlightRestoreObserver(); invalidateNormalizedTextMapCache(); highlightRestoreAttemptCount = 0;
    const currentUrl = safeHref(), parsedUrl = resolveUrl(currentUrl);
    const saved = (parsedUrl && isCatalogPathname(parsedUrl.pathname)) || isEndSummaryRoute(currentUrl) ? [] : loadHighlightsFromStorage();
    if (!saved.length) return void clearRenderedHighlights();
    const attempt = () => { const res = renderHighlights(); if (!res.savedCount || res.renderedCount >= res.savedCount) stopHighlightRestoreObserver(); };
    attempt();
    if (activeHighlightRanges.length >= saved.length || typeof MutationObserver !== "function") return;
    const startObs = (runInitialAttempt) => {
      if (!doc()?.body) return;
      if (runInitialAttempt) {
        attempt();
        if (activeHighlightRanges.length >= loadHighlightsFromStorage().length) return;
      }
      const ok = startFlaggedSub("hlRestore", "highlight_restore", (records) => {
        if (deferOnHidden("hlRestore")) return;
        if (highlightRestoreAttemptCount >= MAX_HIGHLIGHT_RESTORE_ATTEMPTS) return stopHighlightRestoreObserver();
        if (!Array.isArray(records) || !records.some((r) => isChildListRec(r) && Array.from(r.addedNodes || []).some((n) => !isTrivialMutationNode(n)))) return;
        const delay = Math.min(1200, HIGHLIGHT_RESTORE_DEBOUNCE_MS * Math.pow(2, Math.min(highlightRestoreAttemptCount, 3)));
        const isFinal = (highlightRestoreAttemptCount += 1) >= MAX_HIGHLIGHT_RESTORE_ATTEMPTS;
        setTimer("highlightRestore", delay, () => { if (deferOnHidden("hlRestore")) return; attempt(); if (isFinal) stopHighlightRestoreObserver(); });
      });
      if (!ok) return stopHighlightRestoreObserver();
      setTimer("highlightRestoreStop", 15000, stopHighlightRestoreObserver);
    };
    const d = doc();
    if (d?.body) startObs(false); else tryRun(() => d?.addEventListener?.("DOMContentLoaded", () => startObs(true), { once: true }));
  }

  const ACTIVITY_SCHEMA_VERSION = 1;
  const ACTIVITY_FLUSH_BATCH_SIZE = 10;
  const ACTIVITY_FLUSH_INTERVAL_MS = 1500;
  const ACTIVITY_MAX_EVENTS_PER_POST = 32;
  const ACTIVITY_MAX_POST_BYTES = 64 * 1024;
  const ACTIVITY_MAX_QUEUE_LEN = 128;
  const ACTIVITY_CLICK_COALESCE_MS = 150;
  const ACTIVITY_INPUT_DEBOUNCE_MS = 1500;
  const ACTIVITY_DRAFT_PAUSE_MS = 4000;
  const ACTIVITY_DRAFT_MIN_DELTA_CHARS = 20;
  const ACTIVITY_DRAFT_MIN_ELAPSED_MS = 30000;
  const ACTIVITY_MAX_LABEL_CHARS = 120;
  const ACTIVITY_MAX_INPUT_VALUE_CHARS = 500;
  const ACTIVITY_MAX_SUBMIT_ANSWER_CHARS = 2000;
  const ACTIVITY_MAX_ESSAY_CHARS = 32768;

  const ACTIVITY_BLOCKED_PATH_RE = /(login|sso|signin|auth|register|logout|account|user|pay|vip|order|checkout)/i;
  const ACTIVITY_SENSITIVE_QUERY_PARAM_RE = /^(?:token|access_?token|refresh_?token|id_?token|auth_?token|koo_?token|ticket|st|tgt|auth|authorization|password|passwd|pwd|secret|cookie|session_?token|session_?cookie|sid|xdf_?sid|jsessionid|sms_?code|verify_?code|vcode|captcha|phone|mobile|tel|email|api_?key|access_?key|private_?key|secret_?key|sign|signature)$/i;
  const ACTIVITY_SENSITIVE_INPUT_TYPES = new Set(["password", "tel", "email", "hidden"]);
  const ACTIVITY_NON_TEXT_INPUT_TYPES = new Set([
    "radio", "checkbox", "button", "submit", "reset", "image", "file", "range", "color",
    "password", "tel", "email", "hidden",
  ]);
  const ACTIVITY_SENSITIVE_ANCESTOR_CLASS_RE = /(?:dxlogin|geetest|uverify|login|auth|captcha|verify|pay|vip)/i;
  const ACTIVITY_SENSITIVE_ANCESTOR_ID_RE = /(?:dxlogin|geetest|xdf-slide|uverify|login|auth|captcha|verify|pay|vip)/i;
  const ACTIVITY_SENSITIVE_FIELD_ATTR_RE = /password|passwd|pwd|sms|code|captcha|verify|vcode|phone|mobile|tel|email|token|cookie|secret|account|card|cvv|验证码|密码|手机|邮箱|账号/i;
  const ACTIVITY_CLICK_TAGS = new Set(["BUTTON", "A", "INPUT", "SELECT", "TEXTAREA", "LI"]);
  const ACTIVITY_CLICK_ROLES = new Set(["button", "tab", "option", "radio", "checkbox"]);
  const ACTIVITY_CLICK_CLASS_RE = /(?:btn|tab|option|checked|audio|record|speed|progress|style_single-|style_multiple-|style_checkbox-)/i;
  const ACTIVITY_OPTION_CLASS_RE = /(?:style_single-|style_multiple-|style_checkbox-|choice-item|option-item)/i;
  const ACTIVITY_OPTION_ROLES = new Set(["option", "radio", "checkbox"]);
  const ACTIVITY_OPTION_CHECKED_CLASS_RE = /(?:^|[\s_-])(?:checked|selected|active)(?:$|[\s_-]|__)/i;
  const ACTIVITY_MEDIA_EVENTS = ["play", "pause", "seeking", "seeked", "ratechange", "ended", "timeupdate", "emptied", "loadstart"];
  const ACTIVITY_SEG_TO_SKILL = { listen: "listening", read: "reading", write: "writing", speak: "speaking" };
  const ACTIVITY_SUBMIT_ENDPOINTS = [
    ["startexam", "startexam"],
    ["continuetest", "continuetest"],
    ["submitsingleuseranswer", "submitsingleuseranswer"],
    ["insertorupdatenote", "insertorupdatenote"],
    ["saveusernote", "saveUserNote"],
    ["submitoralanswer", "submitOralAnswer"],
    ["gettestresultinfobyresultid", "getTestResultInfoByResultId"],
    ["getmockreport", "getMockReport"],
  ];

  const activityQueue = [];
  const lastCommittedInputByKey = new Map();
  const pendingInputTimers = new Map();
  const draftStateByKey = new Map();
  const composingElements = typeof WeakSet === "function" ? new WeakSet() : null;
  const mediaStateByEl = typeof WeakMap === "function" ? new WeakMap() : null;
  let lastActivityHref = "";
  let lastClickTarget = null;
  let lastClickSig = "";
  let lastClickAtMs = 0;
  let activeDraftEl = null;
  let activeDraftHref = "";

  const hasPracticeActivityHandler = () => Boolean(getMessageHandler("ieltsWorkbenchPracticeActivity"));

  const elementClassString = (el) => {
    if (!el) return "";
    if (typeof el.className === "string") return el.className;
    if (typeof el.className?.baseVal === "string") return el.className.baseVal;
    return strVal(el.getAttribute?.("class"));
  };

  function sanitizeActivityUrl(rawUrl) {
    const raw = String(rawUrl || "").trim();
    if (!raw) return "";
    if (/^blob:/i.test(raw)) return raw;
    const parsed = resolveUrl(raw);
    if (!parsed) return raw;
    const protocol = lower(parsed.protocol);
    if (protocol !== "https:" && protocol !== "http:") return "";
    const kept = [];
    tryRun(() => {
      parsed.searchParams.forEach((val, key) => {
        if (!ACTIVITY_SENSITIVE_QUERY_PARAM_RE.test(String(key || "").trim())) kept.push([key, val]);
      });
    });
    const search = kept.length
      ? `?${kept.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join("&")}`
      : "";
    return `${parsed.origin}${parsed.pathname}${search}${parsed.hash || ""}`;
  }

  function isActivityBlockedRoute(rawUrl) {
    const parsed = resolveUrl(rawUrl || safeHref());
    if (!parsed) return true;
    const protocol = lower(parsed.protocol);
    const host = lower(parsed.hostname).replace(/\.+$/, "");
    if ((protocol !== "https:" && protocol !== "http:") || !KOOLEARN_HOSTS.has(host)) return true;
    const pathname = safeDecodePathComponent(parsed.pathname || "");
    return ACTIVITY_BLOCKED_PATH_RE.test(pathname);
  }

  const LOGIN_OVERLAY_SELECTOR = '.dxlogin-root, [class*="dxlogin"]';
  const LOGIN_OVERLAY_CACHE_TTL_MS = 500;
  const loginOverlayCache = { present: false, nodes: [], dirty: true, checkedAt: 0 };

  function invalidateLoginOverlayCache() {
    loginOverlayCache.dirty = true;
  }

  const isLoginOverlayCandidate = (n) => isConnectedEl(n) && (
    elementClassString(n).includes("dxlogin") ||
    strVal(n?.getAttribute?.("class")).includes("dxlogin")
  );

  function isLoginOverlayPresent() {
    if (loginRoute.dxPortalOpen) return true;
    const now = tryRun(() => Date.now(), 0);
    if (!loginOverlayCache.dirty) {
      const ttlFresh = loginOverlayCache.checkedAt > 0 && now >= loginOverlayCache.checkedAt && (now - loginOverlayCache.checkedAt) < LOGIN_OVERLAY_CACHE_TTL_MS;
      if (loginOverlayCache.nodes.length > 0) {
        const candidates = loginOverlayCache.nodes.filter(isLoginOverlayCandidate);
        loginOverlayCache.nodes = candidates;
        if (candidates.length > 0) {
          const visible = candidates.some((n) => !isElementHiddenBySite(n));
          loginOverlayCache.present = visible;
          if (visible || ttlFresh) return visible;
        } else {
          loginOverlayCache.present = false;
          if (ttlFresh) return false;
        }
      } else if (ttlFresh) {
        return loginOverlayCache.present;
      }
    }
    const nodes = safeQueryAll(LOGIN_OVERLAY_SELECTOR).filter(isConnectedEl);
    const visible = nodes.some((n) => !isElementHiddenBySite(n));
    loginOverlayCache.nodes = nodes;
    loginOverlayCache.present = visible;
    loginOverlayCache.dirty = false;
    loginOverlayCache.checkedAt = now;
    return visible;
  }

  function isActivityBlockedNow(rawUrl) {
    return isActivityBlockedRoute(rawUrl || safeHref()) || isLoginOverlayPresent();
  }

  function isSensitiveElement(el) {
    if (!isEl(el)) return false;
    if (upperTag(el) === "INPUT") {
      const propType = lower(el.type).trim();
      const attrType = lower(el.getAttribute?.("type")).trim();
      if (ACTIVITY_SENSITIVE_INPUT_TYPES.has(propType) || ACTIVITY_SENSITIVE_INPUT_TYPES.has(attrType)) return true;
    }
    const attrNames = ["autocomplete", "name", "id", "placeholder", "aria-label"];
    for (const attr of attrNames) {
      const aVal = strVal(el.getAttribute?.(attr));
      if (aVal && ACTIVITY_SENSITIVE_FIELD_ATTR_RE.test(aVal)) return true;
    }
    for (const prop of ["autocomplete", "name", "id", "placeholder"]) {
      const pVal = typeof el[prop] === "string" ? el[prop] : "";
      if (pVal && ACTIVITY_SENSITIVE_FIELD_ATTR_RE.test(pVal)) return true;
    }
    return walkAncestors(el, 32, (cur) => {
      if (!isEl(cur)) return false;
      const cls = elementClassString(cur);
      if (cls && ACTIVITY_SENSITIVE_ANCESTOR_CLASS_RE.test(cls)) return true;
      const idStr = strVal(cur.id || cur.getAttribute?.("id"));
      return Boolean(idStr && ACTIVITY_SENSITIVE_ANCESTOR_ID_RE.test(idStr));
    });
  }

  function isSensitiveForm(formEl) {
    if (!isEl(formEl) || isSensitiveElement(formEl)) return true;
    const inputs = tryRun(() => Array.from(formEl.querySelectorAll?.("input, textarea, select") || []), []);
    return inputs.some((inp) => isSensitiveElement(inp));
  }

  function resolveActivitySkill(href) {
    const seg = extractSkillSegmentFromPath(resolveUrl(href)?.pathname || "");
    if (seg && ACTIVITY_SEG_TO_SKILL[seg]) return ACTIVITY_SEG_TO_SKILL[seg];
    return inferSkillHint(href, cleanText(doc()?.title || ""), []) || "unknown";
  }

  function extractQuestionNumFromElement(el) {
    if (!isEl(el)) return null;
    const parsePositive = (raw) => {
      const m = String(raw || "").match(/(\d+)/);
      if (!m) return null;
      const n = parseInt(m[1], 10);
      return Number.isFinite(n) && n > 0 && n <= 200 ? n : null;
    };
    const idStr = strVal(el.id || el.getAttribute?.("id"));
    const titleNum = idStr.match(/titleNum(\d+)/i);
    if (titleNum) return parsePositive(titleNum[1]);
    let found = null;
    walkAncestors(el, 6, (cur) => {
      if (!isEl(cur)) return false;
      const raw = cur.dataset?.qnum ?? cur.getAttribute?.("data-qnum") ?? cur.getAttribute?.("data-question-num") ?? cur.getAttribute?.("data-q-num");
      if (raw != null && String(raw).trim() !== "") {
        found = parsePositive(raw);
        return found !== null;
      }
      return false;
    });
    if (found !== null) return found;
    const nameStr = strVal(el.name || el.getAttribute?.("name"));
    const nameMatch = nameStr.match(/^q(?:uestion)?[_-]?(\d+)$/i);
    return nameMatch ? parsePositive(nameMatch[1]) : null;
  }

  function stripCssModuleHashes(rawClass) {
    const tokens = String(rawClass || "").trim().split(/\s+/).filter(Boolean);
    if (!tokens.length) return "";
    const out = [];
    const seen = new Set();
    for (const tok of tokens) {
      const stripped = tok.replace(/__[A-Za-z0-9_-]+$/, "");
      if (stripped && !seen.has(stripped)) {
        seen.add(stripped);
        out.push(stripped);
        if (out.length >= 4) break;
      }
    }
    return out.join(" ").slice(0, 120);
  }

  function describeActivityTarget(el, opts) {
    const empty = { tag: opts?.fallbackTag || "", role: "", id: "", q_num: null, class_prefix: "", label: "" };
    if (!isEl(el)) return empty;
    const tag = lower(el.tagName || "");
    const role = cleanText(el.getAttribute?.("role") || "").slice(0, 48);
    const id = cleanText(el.id || el.getAttribute?.("id") || "").slice(0, 80);
    const qNum = extractQuestionNumFromElement(el);
    const classPrefix = stripCssModuleHashes(elementClassString(el));
    const isEditable = tag === "input" || tag === "textarea" || tag === "select" || isContentEditableNode(el);
    let label = "";
    if (opts?.includeLabel !== false) {
      const explicitLabel = cleanText(el.getAttribute?.("aria-label") || el.getAttribute?.("title") || "");
      label = (isEditable ? explicitLabel : explicitLabel || cleanText(fastText(el, 180))).slice(0, ACTIVITY_MAX_LABEL_CHARS);
    }
    return { tag, role, id, q_num: qNum, class_prefix: classPrefix, label };
  }

  function buildActivityEvent(kind, targetEl, payload, opts) {
    const href = opts?.href || safeHref();
    return {
      ts_ms: tryRun(() => Date.now(), 0),
      kind: String(kind || ""),
      route_url: sanitizeActivityUrl(href),
      passage_key: canonicalPageIdentity(href) || "",
      skill: resolveActivitySkill(href),
      entity_id: opts?.entityId !== undefined ? String(opts.entityId || "") : extractPrimaryRouteId(href) || "",
      result_id: opts?.resultId !== undefined ? String(opts.resultId || "") : extractRouteResultId(href) || "",
      is_trusted: opts?.isTrusted !== undefined ? Boolean(opts.isTrusted) : true,
      target: describeActivityTarget(targetEl, opts?.targetOpts),
      payload: isPlainObj(payload) ? payload : {},
    };
  }

  const ACTIVITY_UTF8_ENCODER = typeof TextEncoder === "function" ? tryRun(() => new TextEncoder(), null) : null;

  function utf8ByteLength(str) {
    const s = String(str || "");
    if (ACTIVITY_UTF8_ENCODER) {
      const n = tryRun(() => ACTIVITY_UTF8_ENCODER.encode(s).length, -1);
      if (n >= 0) return n;
    }
    let bytes = 0;
    for (let i = 0; i < s.length; i += 1) {
      const c = s.charCodeAt(i);
      if (c < 0x80) bytes += 1;
      else if (c < 0x800) bytes += 2;
      else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) { bytes += 4; i += 1; }
      else bytes += 3;
    }
    return bytes;
  }

  const ACTIVITY_ENVELOPE_PREFIX = `{"schema_version":${ACTIVITY_SCHEMA_VERSION},"events":[`;
  const ACTIVITY_ENVELOPE_SUFFIX = "]}";
  const ACTIVITY_ENVELOPE_OVERHEAD = utf8ByteLength(ACTIVITY_ENVELOPE_PREFIX + ACTIVITY_ENVELOPE_SUFFIX);
  const ACTIVITY_SINGLE_EVENT_BUDGET = ACTIVITY_MAX_POST_BYTES - ACTIVITY_ENVELOPE_OVERHEAD;

  function fitSingleActivityEventToBudget(event, maxEventBytes = ACTIVITY_SINGLE_EVENT_BUDGET) {
    let json = JSON.stringify(event);
    let bytes = utf8ByteLength(json);
    if (bytes <= maxEventBytes) return { json, bytes };
    const copy = { ...event, payload: { ...(event.payload || {}) } };
    for (const key of ["essay_text", "submitted_answer", "value", "prev_value"]) {
      while (typeof copy.payload[key] === "string" && copy.payload[key].length > 256 && bytes > maxEventBytes) {
        const nextLen = Math.max(256, Math.floor(copy.payload[key].length * 0.7));
        copy.payload[key] = copy.payload[key].slice(0, nextLen);
        json = JSON.stringify(copy);
        bytes = utf8ByteLength(json);
      }
    }
    return { json, bytes };
  }

  function flushActivityQueue() {
    clearTimer("activityFlush");
    if (!activityQueue.length) return 0;
    const handler = getMessageHandler("ieltsWorkbenchPracticeActivity");
    if (!handler) {
      activityQueue.length = 0;
      return 0;
    }
    const items = activityQueue.splice(0, activityQueue.length);
    let sentPosts = 0;
    let chunk = [];
    const postChunk = () => {
      if (!chunk.length) return;
      const envelopeJson = `${ACTIVITY_ENVELOPE_PREFIX}${chunk.join(",")}${ACTIVITY_ENVELOPE_SUFFIX}`;
      chunk = [];
      try {
        handler.postMessage(envelopeJson);
        sentPosts += 1;
      } catch (err) {
        recordBridgeError("ipc_practice_activity", err);
      }
    };
    let chunkBytes = ACTIVITY_ENVELOPE_OVERHEAD;
    for (const rawEv of items) {
      let fitted;
      try {
        fitted = fitSingleActivityEventToBudget(rawEv);
      } catch (err) {
        recordBridgeError("ipc_practice_activity", err);
        continue;
      }
      if (typeof fitted.json !== "string") continue;
      const sepBytes = chunk.length > 0 ? 1 : 0;
      if (chunk.length > 0 && (chunk.length >= ACTIVITY_MAX_EVENTS_PER_POST || chunkBytes + sepBytes + fitted.bytes > ACTIVITY_MAX_POST_BYTES)) {
        postChunk();
        chunkBytes = ACTIVITY_ENVELOPE_OVERHEAD;
      }
      chunkBytes += (chunk.length > 0 ? 1 : 0) + fitted.bytes;
      chunk.push(fitted.json);
    }
    postChunk();
    return sentPosts;
  }

  function enqueueActivityEvent(event, immediate = false) {
    if (!event || !hasPracticeActivityHandler()) return false;
    if (activityQueue.length >= ACTIVITY_MAX_QUEUE_LEN) activityQueue.shift();
    activityQueue.push(event);
    if (immediate || activityQueue.length >= ACTIVITY_FLUSH_BATCH_SIZE) {
      flushActivityQueue();
    } else if (!hasTimer("activityFlush")) {
      setTimer("activityFlush", ACTIVITY_FLUSH_INTERVAL_MS, flushActivityQueue);
    }
    return true;
  }

  const isContentEditableNode = (el) => {
    if (!isEl(el)) return false;
    const ce = el.getAttribute?.("contenteditable");
    return el.isContentEditable === true || ce === "" || lower(ce) === "true";
  };

  function findEssayHostElement(el) {
    if (!isEl(el)) return null;
    if (upperTag(el) === "TEXTAREA") return el;
    let root = null;
    walkAncestors(el, 16, (cur) => {
      if (!isEl(cur)) return false;
      if (isContentEditableNode(cur)) {
        root = cur;
        return false;
      }
      return Boolean(root);
    });
    return root;
  }

  function isShortInputElement(el) {
    if (!isEl(el)) return false;
    const tag = upperTag(el);
    if (tag === "SELECT") return true;
    if (tag !== "INPUT") return false;
    const t = lower(el.getAttribute?.("type") || el.type || "text").trim() || "text";
    return !ACTIVITY_NON_TEXT_INPUT_TYPES.has(t);
  }

  function isRadioOrCheckboxInput(el) {
    if (!isEl(el) || upperTag(el) !== "INPUT") return false;
    const t = lower(el.getAttribute?.("type") || el.type || "").trim();
    return t === "radio" || t === "checkbox";
  }

  function resolveFieldKey(el, passageKey) {
    const id = cleanText(el?.id || el?.getAttribute?.("id") || "");
    if (id) return id.slice(0, 80);
    const qNum = extractQuestionNumFromElement(el);
    if (qNum !== null) return `q_${qNum}`;
    const name = cleanText(el?.name || el?.getAttribute?.("name") || "");
    if (name) return name.slice(0, 80);
    const cls = stripCssModuleHashes(elementClassString(el));
    return `${passageKey || "page"}:${lower(el?.tagName || "input")}:${cls || "field"}`.slice(0, 120);
  }

  function readShortInputValue(el) {
    if (!isEl(el)) return "";
    return String(el.value ?? "").slice(0, ACTIVITY_MAX_INPUT_VALUE_CHARS);
  }

  function clearPendingInputTimer(stateKey) {
    const entry = pendingInputTimers.get(stateKey);
    if (!entry) return;
    if (entry.timerId != null) tryRun(() => clearTimeout(entry.timerId));
    pendingInputTimers.delete(stateKey);
  }

  function commitShortInputElement(el, trigger, explicitHref, opts) {
    if (!hasPracticeActivityHandler() || !isShortInputElement(el)) return false;
    const href = explicitHref || safeHref();
    if ((!opts?.skipBlockedCheck && isActivityBlockedNow(href)) || isSensitiveElement(el)) return false;
    const passageKey = canonicalPageIdentity(href) || "";
    const fieldKey = resolveFieldKey(el, passageKey);
    const stateKey = `${passageKey}::${fieldKey}`;
    clearPendingInputTimer(stateKey);
    const value = readShortInputValue(el);
    const hasPrev = lastCommittedInputByKey.has(stateKey);
    const prevValue = hasPrev ? lastCommittedInputByKey.get(stateKey) : "";
    if (!hasPrev && value === "") return false;
    if (hasPrev && value === prevValue) return false;
    touchLru(lastCommittedInputByKey, stateKey, value, 128);
    return enqueueActivityEvent(
      buildActivityEvent("web_input_commit", el, {
        field_key: fieldKey,
        value,
        prev_value: prevValue,
        trigger: String(trigger || "change"),
      }, { href }),
      false
    );
  }

  function scheduleShortInputDebounce(el, opts) {
    if (!hasPracticeActivityHandler() || !isShortInputElement(el)) return;
    const href = safeHref();
    if ((!opts?.skipBlockedCheck && isActivityBlockedNow(href)) || isSensitiveElement(el)) return;
    const passageKey = canonicalPageIdentity(href) || "";
    const fieldKey = resolveFieldKey(el, passageKey);
    const stateKey = `${passageKey}::${fieldKey}`;
    clearPendingInputTimer(stateKey);
    const timerId = tryRun(() => setTimeout(() => {
      pendingInputTimers.delete(stateKey);
      safeRun(() => {
        if (composingElements?.has(el)) return;
        commitShortInputElement(el, "debounce", href);
      }, "activity_input_debounce");
    }, ACTIVITY_INPUT_DEBOUNCE_MS), null);
    if (timerId != null) pendingInputTimers.set(stateKey, { timerId, el, href });
  }

  function readEssayTextFromElement(el) {
    if (!isEl(el)) return "";
    const raw = upperTag(el) === "TEXTAREA"
      ? normalizeWritingParagraphText(typeof el.value === "string" ? el.value : extractWritingBlockText(el))
      : extractWritingBlockText(el);
    return String(raw || "").slice(0, ACTIVITY_MAX_ESSAY_CHARS);
  }

  function resolveWritingTaskTypeForActivity(href, taskTypeHint) {
    const direct = normalizeWritingTaskToken(taskTypeHint || "");
    if (direct) return direct;
    const parsed = resolveUrl(href);
    return inferWritingTaskType(parsed, null, []) || inferWritingTaskFromText(doc()?.title || "") || "";
  }

  function emitDraftSnapshotFromText(rawEssayText, opts) {
    if (!hasPracticeActivityHandler()) return false;
    const href = opts?.href || safeHref();
    if (!opts?.skipBlockedCheck && isActivityBlockedNow(href)) return false;
    const essayText = String(rawEssayText || "").trim().slice(0, ACTIVITY_MAX_ESSAY_CHARS);
    if (!essayText) return false;
    const draftKey = canonicalPageIdentity(href) || canonicalRouteUrl(href) || "writing";
    const prev = draftStateByKey.get(draftKey) || { lastHash: "", lastCharCount: 0, lastAtMs: 0 };
    const contentHash = fnv1aHex(essayText);
    if (prev.lastHash === contentHash) return false;
    const now = tryRun(() => Date.now(), 0);
    const charCount = essayText.length;
    const charDelta = charCount - (prev.lastCharCount || 0);
    if (opts?.enforcePauseThresholds) {
      const elapsed = prev.lastAtMs > 0 ? Math.max(0, now - prev.lastAtMs) : 0;
      if (Math.abs(charDelta) < ACTIVITY_DRAFT_MIN_DELTA_CHARS && elapsed < ACTIVITY_DRAFT_MIN_ELAPSED_MS) return false;
    }
    touchLru(draftStateByKey, draftKey, { lastHash: contentHash, lastCharCount: charCount, lastAtMs: now }, 16);
    const wordCount = essayText.split(RE_WS).filter(Boolean).length;
    const taskType = resolveWritingTaskTypeForActivity(href, opts?.taskTypeHint);
    return enqueueActivityEvent(
      buildActivityEvent("web_draft_snapshot", opts?.targetEl || null, {
        task_type: taskType,
        word_count: wordCount,
        char_count: charCount,
        char_delta: charDelta,
        content_hash: contentHash,
        essay_text: essayText,
        trigger: String(opts?.trigger || "pause"),
      }, { href }),
      Boolean(opts?.immediate)
    );
  }

  function captureDraftFromElement(el, trigger, opts) {
    if (!hasPracticeActivityHandler() || !isEl(el)) return false;
    const href = opts?.href || safeHref();
    if ((!opts?.skipBlockedCheck && isActivityBlockedNow(href)) || isSensitiveElement(el)) return false;
    const essayText = readEssayTextFromElement(el);
    if (!essayText) return false;
    return emitDraftSnapshotFromText(essayText, {
      href,
      targetEl: el,
      trigger,
      enforcePauseThresholds: Boolean(opts?.enforcePauseThresholds),
      immediate: Boolean(opts?.immediate),
      skipBlockedCheck: true,
    });
  }

  function scheduleDraftPauseSnapshot(el, opts) {
    if (!hasPracticeActivityHandler() || !isEl(el)) return;
    const href = safeHref();
    if ((!opts?.skipBlockedCheck && isActivityBlockedNow(href)) || isSensitiveElement(el)) return;
    activeDraftEl = el;
    activeDraftHref = href;
    setTimer("activityDraftPause", ACTIVITY_DRAFT_PAUSE_MS, () => {
      safeRun(() => {
        if (composingElements?.has(el)) return;
        captureDraftFromElement(el, "pause", { href, enforcePauseThresholds: true });
      }, "activity_draft_pause");
    });
  }

  function flushPendingInputsAndDraftForLeave(leaveHref, trigger) {
    if (!hasPracticeActivityHandler()) return;
    const href = leaveHref || safeHref();
    for (const [stateKey, entry] of Array.from(pendingInputTimers.entries())) {
      clearPendingInputTimer(stateKey);
      safeRun(() => commitShortInputElement(entry.el, trigger, entry.href || href), "activity_leave_input");
    }
    clearTimer("activityDraftPause");
    if (activeDraftEl) {
      const targetEl = activeDraftEl;
      const targetHref = activeDraftHref || href;
      activeDraftEl = null;
      activeDraftHref = "";
      safeRun(() => captureDraftFromElement(targetEl, trigger, { href: targetHref }), "activity_leave_draft");
    } else if (/\/write\/answer(?:\/|$)/i.test(normPathOf(href)) && !isActivityBlockedNow(href)) {
      const ta = firstVisible(['[class*="user-answer-card"] textarea', "textarea", '[contenteditable="true"]']);
      if (ta && !isSensitiveElement(ta)) {
        safeRun(() => captureDraftFromElement(ta, trigger, { href }), "activity_leave_dom_draft");
      }
    }
  }

  function flushPendingActivityAndQueue(trigger) {
    if (!hasPracticeActivityHandler()) return 0;
    flushPendingInputsAndDraftForLeave(safeHref(), trigger);
    return flushActivityQueue();
  }

  function flushPracticeActivity() {
    return tryRun(() => flushPendingActivityAndQueue("manual_flush"), 0, "activity_manual_flush");
  }

  function isInteractiveClickNode(el) {
    if (!isEl(el)) return false;
    if (ACTIVITY_CLICK_TAGS.has(upperTag(el))) return true;
    const role = lower(el.getAttribute?.("role")).trim();
    if (role && ACTIVITY_CLICK_ROLES.has(role)) return true;
    if (el.dataset?.qnum != null || el.getAttribute?.("data-qnum") !== null) return true;
    const cls = elementClassString(el);
    return Boolean(cls && ACTIVITY_CLICK_CLASS_RE.test(cls));
  }

  function findClosestInteractiveClickNode(startEl) {
    let found = null;
    const d = doc();
    walkAncestors(startEl, 12, (cur) => {
      if (!isEl(cur) || cur === d?.body || cur === d?.documentElement) return true;
      if (isInteractiveClickNode(cur)) {
        found = cur;
        return true;
      }
      return false;
    });
    return found;
  }

  function findClosestCustomOptionNode(startEl) {
    if (!isEl(startEl)) return null;
    const startTag = upperTag(startEl);
    if (startTag === "INPUT" || startTag === "TEXTAREA" || startTag === "SELECT") return null;
    let found = null;
    const d = doc();
    walkAncestors(startEl, 6, (cur) => {
      if (!isEl(cur) || cur === d?.body || cur === d?.documentElement) return true;
      const cls = elementClassString(cur);
      const role = lower(cur.getAttribute?.("role")).trim();
      const hasOptionAttr = cur.getAttribute?.("data-option") !== null || cur.getAttribute?.("data-value") !== null;
      const hasQNum = cur.dataset?.qnum != null || cur.getAttribute?.("data-qnum") !== null;
      if ((cls && ACTIVITY_OPTION_CLASS_RE.test(cls)) || (role && ACTIVITY_OPTION_ROLES.has(role)) || hasOptionAttr || hasQNum) {
        if (cur.querySelector?.('input[type="radio"], input[type="checkbox"]')) return true;
        if (hasQNum && !(cls && ACTIVITY_OPTION_CLASS_RE.test(cls)) && !role && !hasOptionAttr) {
          if (cur.querySelector?.("input, textarea, select")) return true;
        }
        found = cur;
        return true;
      }
      return false;
    });
    return found;
  }

  function onActivityClick(evt) {
    if (!hasPracticeActivityHandler() || evt?.isTrusted === false) return;
    const rawNode = (typeof evt?.composedPath === "function" ? tryRun(() => evt.composedPath()?.[0], null) : null) || evt?.target || null;
    const rawEl = isEl(rawNode) ? rawNode : rawNode?.parentElement || rawNode?.parentNode || null;
    if (!isEl(rawEl) || isActivityBlockedNow() || isSensitiveElement(rawEl)) return;
    const resolved = findClosestInteractiveClickNode(rawEl);
    if (!resolved || isSensitiveElement(resolved)) return;
    const now = tryRun(() => Date.now(), 0);
    const targetDesc = describeActivityTarget(resolved);
    const sig = `${targetDesc.tag}#${targetDesc.id}.${targetDesc.class_prefix}:${targetDesc.q_num ?? ""}:${targetDesc.label}`;
    if (lastClickAtMs > 0 && now - lastClickAtMs < ACTIVITY_CLICK_COALESCE_MS && (resolved === lastClickTarget || sig === lastClickSig)) {
      return;
    }
    lastClickTarget = resolved;
    lastClickSig = sig;
    lastClickAtMs = now;
    const clickPayload = {};
    if (upperTag(resolved) === "A") {
      const rawHref = strVal(resolved.getAttribute?.("href") || resolved.href);
      if (rawHref && !/^javascript:/i.test(rawHref)) clickPayload.href = sanitizeActivityUrl(rawHref);
    } else if (upperTag(resolved) === "INPUT") {
      clickPayload.input_type = lower(resolved.getAttribute?.("type") || resolved.type || "text") || "text";
    }
    const clickEvent = buildActivityEvent("web_click", resolved, clickPayload, { isTrusted: true });
    clickEvent.target = targetDesc;
    enqueueActivityEvent(clickEvent, false);

    const optEl = findClosestCustomOptionNode(rawEl);
    if (optEl && !isSensitiveElement(optEl)) {
      const href = safeHref();
      const passageKey = canonicalPageIdentity(href) || "";
      const fieldKey = resolveFieldKey(optEl, passageKey);
      const optVal = cleanText(
        optEl.getAttribute?.("data-option") || optEl.getAttribute?.("data-value") ||
        optEl.dataset?.option || optEl.dataset?.value || fastText(optEl, 120) || ""
      ).slice(0, 120);
      const cls = elementClassString(optEl);
      const ariaChecked = lower(optEl.getAttribute?.("aria-checked") || "");
      const isToggleMulti = /(?:style_checkbox-|style_multiple-)/i.test(cls) || lower(optEl.getAttribute?.("role")) === "checkbox";
      const currentlySelected = ariaChecked === "true" || ACTIVITY_OPTION_CHECKED_CLASS_RE.test(cls);
      const checked = ariaChecked === "false" ? true : isToggleMulti ? !currentlySelected : true;
      enqueueActivityEvent(
        buildActivityEvent("web_option_select", optEl, {
          field_key: fieldKey,
          value: optVal,
          checked,
          trigger: "click",
        }, { href, isTrusted: true }),
        false
      );
    }
  }

  function onActivityInput(evt) {
    if (!hasPracticeActivityHandler()) return;
    const target = evt?.target;
    if (!isEl(target) || isActivityBlockedNow() || isSensitiveElement(target)) return;
    if (evt?.isComposing === true || composingElements?.has(target)) return;
    const essayHost = findEssayHostElement(target);
    if (essayHost) {
      if (essayHost !== target && isSensitiveElement(essayHost)) return;
      if (composingElements?.has(essayHost)) return;
      scheduleDraftPauseSnapshot(essayHost, { skipBlockedCheck: true });
      return;
    }
    if (isShortInputElement(target)) scheduleShortInputDebounce(target, { skipBlockedCheck: true });
  }

  function onActivityChange(evt) {
    if (!hasPracticeActivityHandler()) return;
    const target = evt?.target;
    if (!isEl(target) || isActivityBlockedNow() || isSensitiveElement(target)) return;
    if (isRadioOrCheckboxInput(target)) {
      const href = safeHref();
      const passageKey = canonicalPageIdentity(href) || "";
      const fieldKey = cleanText(target.name || target.getAttribute?.("name") || "") || resolveFieldKey(target, passageKey);
      const value = cleanText(target.value || target.getAttribute?.("value") || target.getAttribute?.("data-option") || "").slice(0, 120);
      enqueueActivityEvent(
        buildActivityEvent("web_option_select", target, {
          field_key: fieldKey,
          value,
          checked: Boolean(target.checked),
          trigger: "change",
        }, { href, isTrusted: evt?.isTrusted !== false }),
        false
      );
      return;
    }
    if (isShortInputElement(target)) commitShortInputElement(target, "change", undefined, { skipBlockedCheck: true });
  }

  function onActivityBlur(evt) {
    if (!hasPracticeActivityHandler()) return;
    const target = evt?.target;
    if (!isEl(target) || isActivityBlockedNow() || isSensitiveElement(target)) return;
    const essayHost = findEssayHostElement(target);
    if (essayHost) {
      if (essayHost !== target && isSensitiveElement(essayHost)) return;
      clearTimer("activityDraftPause");
      if (activeDraftEl === essayHost) { activeDraftEl = null; activeDraftHref = ""; }
      captureDraftFromElement(essayHost, "blur", { skipBlockedCheck: true });
      return;
    }
    if (isShortInputElement(target)) commitShortInputElement(target, "blur", undefined, { skipBlockedCheck: true });
  }

  function onActivityCompositionStart(evt) {
    if (!hasPracticeActivityHandler()) return;
    const target = evt?.target;
    if (!isEl(target)) return;
    composingElements?.add(target);
    const essayHost = findEssayHostElement(target);
    if (essayHost) {
      composingElements?.add(essayHost);
      clearTimer("activityDraftPause");
      return;
    }
    if (isShortInputElement(target)) {
      const passageKey = canonicalPageIdentity(safeHref()) || "";
      clearPendingInputTimer(`${passageKey}::${resolveFieldKey(target, passageKey)}`);
    }
  }

  function onActivityCompositionEnd(evt) {
    if (!hasPracticeActivityHandler()) return;
    const target = evt?.target;
    if (!isEl(target)) return;
    composingElements?.delete(target);
    const essayHost = findEssayHostElement(target);
    if (essayHost) {
      composingElements?.delete(essayHost);
      if (!isActivityBlockedNow() && !isSensitiveElement(essayHost)) scheduleDraftPauseSnapshot(essayHost, { skipBlockedCheck: true });
      return;
    }
    if (isShortInputElement(target)) commitShortInputElement(target, "compositionend");
  }

  function onActivityFormSubmit(evt) {
    if (!hasPracticeActivityHandler() || evt?.isTrusted === false) return;
    const formEl = isEl(evt?.target) ? evt.target : null;
    if (!formEl || isActivityBlockedNow() || isSensitiveForm(formEl)) return;
    const method = String(formEl.getAttribute?.("method") || formEl.method || "GET").toUpperCase();
    enqueueActivityEvent(
      buildActivityEvent("web_submit", formEl, {
        endpoint: "dom_form_submit",
        method,
        http_status: 0,
        biz_status: null,
        question_code: "",
        submitted_answer: "",
        essay_text: "",
        duration_sec: null,
        is_formal: true,
      }, { isTrusted: true }),
      true
    );
  }

  function matchActivitySubmitEndpoint(rawUrl) {
    const parsed = resolveUrl(rawUrl);
    if (!parsed) return null;
    const protocol = lower(parsed.protocol);
    const host = lower(parsed.hostname).replace(/\.+$/, "");
    if ((protocol !== "https:" && protocol !== "http:") || !KOOLEARN_HOSTS.has(host)) return null;
    const path = lower(parsed.pathname || "");
    const hit = ACTIVITY_SUBMIT_ENDPOINTS.find(([needle]) => path.includes(needle));
    return hit ? { endpoint: hit[1], parsedUrl: parsed } : null;
  }

  function extractSubmitQuestionCode(parsedUrl, reqBody, respJson) {
    const keys = [
      "childQuestionCode", "child_question_code", "questionCode", "question_code",
      "serialNumber", "serial_number", "questionId", "question_id", "paperId", "paper_id", "id",
    ];
    const respData = unwrapDataObj(respJson);
    const raw =
      extractIdFromObject(reqBody, keys) ||
      qParamOf(parsedUrl, keys) ||
      extractIdFromObject(respData, keys) ||
      extractIdFromObject(respJson, keys);
    return String(raw || "").trim().slice(0, 120);
  }

  function extractSubmitDurationSec(reqBody, respJson) {
    const msKeys = ["recordingTimeConsuming", "timeConsuming", "durationMs", "duration_ms"];
    const secKeys = ["useTime", "use_time", "durationSec", "duration_sec", "duration", "recordingTime", "recording_time"];
    const sources = [reqBody, unwrapDataObj(respJson), respJson].filter(isObj);
    for (const src of sources) {
      for (const k of msKeys) {
        const n = numericField(src[k]);
        if (n !== null && n >= 0) return Math.round((n / 1000) * 1000) / 1000;
      }
      for (const k of secKeys) {
        const n = numericField(src[k]);
        if (n !== null && n >= 0) return n;
      }
    }
    return null;
  }

  function serializeCompactAnswerValue(val) {
    if (val == null) return "";
    if (typeof val === "string") return val.trim().slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS);
    if (typeof val === "number" || typeof val === "boolean") return String(val);
    if (Array.isArray(val)) {
      if (val.length === 1 && (typeof val[0] === "string" || typeof val[0] === "number")) {
        return String(val[0]).trim().slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS);
      }
      return tryRun(() => JSON.stringify(val), "").slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS);
    }
    return isObj(val) ? tryRun(() => JSON.stringify(val), "").slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS) : "";
  }

  function extractSubmittedAnswer(endpoint, reqBody, respJson) {
    const respData = unwrapDataObj(respJson);
    if (endpoint === "submitOralAnswer") {
      for (const src of [reqBody, respData, respJson]) {
        if (!isObj(src)) continue;
        for (const k of ["recordingUrl", "recording_url", "audioUrl", "audio_url", "url"]) {
          if (typeof src[k] === "string" && src[k].trim()) {
            const v = src[k].trim();
            return (/^blob:/i.test(v) ? v : sanitizeActivityUrl(v) || v).slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS);
          }
        }
      }
      return "";
    }
    if (endpoint === "submitsingleuseranswer") {
      if (isObj(reqBody)) {
        for (const k of ["userAnswer", "user_answer", "answer", "answers", "studentAnswer", "myAnswer", "value", "content"]) {
          if (reqBody[k] !== undefined && reqBody[k] !== null) {
            const out = serializeCompactAnswerValue(reqBody[k]);
            if (out) return out;
          }
        }
      }
      return "";
    }
    if (endpoint === "insertorupdatenote") {
      if (isObj(reqBody)) {
        for (const k of ["note", "noteContent", "content", "remark", "text"]) {
          if (typeof reqBody[k] === "string" && reqBody[k].trim()) {
            return reqBody[k].trim().slice(0, ACTIVITY_MAX_SUBMIT_ANSWER_CHARS);
          }
        }
      }
      return "";
    }
    return "";
  }

  function extractSubmitEssayText(endpoint, reqBody, respJson) {
    if (endpoint !== "saveUserNote") return "";
    const fromReq = isObj(reqBody) ? extractEssayTextFromWritingRecord(reqBody) : "";
    const fromResp = !fromReq && isObj(respJson)
      ? extractEssayTextFromWritingRecord(selectBestWritingRecord(extractWritingRecordsFromBody(respJson)) || unwrapDataObj(respJson))
      : "";
    const raw = fromReq || fromResp;
    if (!raw) return "";
    return normalizeWritingParagraphText(stripHtmlOrDecodeEntities(raw)).slice(0, ACTIVITY_MAX_ESSAY_CHARS);
  }

  function emitShadowSubmitEvent(match, method, httpStatus, reqBody, respJson) {
    if (!match || !hasPracticeActivityHandler() || isActivityBlockedNow()) return;
    const { endpoint, parsedUrl } = match;
    const href = safeHref();
    const bizStatus = isObj(respJson) ? (numericField(respJson.status) ?? numericField(respJson.code)) : null;
    const questionCode = extractSubmitQuestionCode(parsedUrl, reqBody, respJson);
    const submittedAnswer = extractSubmittedAnswer(endpoint, reqBody, respJson);
    const essayText = extractSubmitEssayText(endpoint, reqBody, respJson);
    const durationSec = extractSubmitDurationSec(reqBody, respJson);
    const isFormal = endpoint === "saveUserNote"
      ? isFormalWritingSubmit(parsedUrl, reqBody, respJson)
      : endpoint === "submitOralAnswer" || endpoint === "getTestResultInfoByResultId" || endpoint === "getMockReport";
    const resolvedResultId = extractRouteResultId(href) ||
      tokenFromObj(reqBody, REQ_RESULT_ID_KEYS) ||
      tokenFromObj(respJson, RESULT_ID_KEYS) ||
      (endpoint === "submitOralAnswer" && typeof respJson?.data === "number" ? String(respJson.data) : "");
    enqueueActivityEvent(
      buildActivityEvent("web_submit", null, {
        endpoint,
        method: String(method || "GET").toUpperCase(),
        http_status: Number(httpStatus || 0),
        biz_status: bizStatus,
        question_code: questionCode,
        submitted_answer: submittedAnswer,
        essay_text: essayText,
        duration_sec: durationSec,
        is_formal: Boolean(isFormal),
      }, { href, resultId: resolvedResultId }),
      false
    );
    if (endpoint === "saveUserNote" && essayText) {
      const taskHint = extractIdFromObject(reqBody, ["taskType", "task_type", "task"]) ||
        qParamOf(parsedUrl, ["taskType", "task_type", "task"]);
      emitDraftSnapshotFromText(essayText, {
        href,
        taskTypeHint: taskHint,
        trigger: isFormal ? "save_user_note_submit" : "save_user_note_draft",
        immediate: false,
      });
    }
    flushActivityQueue();
  }

  function shadowTapFetchResponse(response, reqUrl, reqMethod, reqBody, reqBodyPromise, readResponseBody) {
    const match = matchActivitySubmitEndpoint(response?.url || reqUrl);
    if (!match || isActivityBlockedNow()) return;
    const bodyPromise = typeof readResponseBody === "function"
      ? readResponseBody()
      : typeof response?.clone === "function" ? createFetchResponseReader(response)() : null;
    const jsonPromise = bodyPromise ? bodyPromise.then((entry) => entry.parseJson(), () => null) : Promise.resolve(null);
    const reqPromise = reqBodyPromise !== null ? reqBodyPromise.catch(() => reqBody) : Promise.resolve(reqBody);
    Promise.all([jsonPromise, reqPromise]).then(([respJson, finalReq]) => safeRun(() => {
      emitShadowSubmitEvent(match, reqMethod, response.status, finalReq || reqBody, respJson);
    }, "activity_fetch_submit")).catch(() => {});
  }

  function shadowTapFetchFailure(reqUrl, reqMethod, reqBody, reqBodyPromise) {
    const match = matchActivitySubmitEndpoint(reqUrl);
    if (!match || isActivityBlockedNow()) return;
    const reqPromise = reqBodyPromise !== null ? reqBodyPromise.catch(() => reqBody) : Promise.resolve(reqBody);
    reqPromise.then((finalReq) => safeRun(() => {
      emitShadowSubmitEvent(match, reqMethod, 0, finalReq || reqBody, null);
    }, "activity_fetch_submit_err")).catch(() => {});
  }

  function shadowTapXhrResponse(xhr, respType, safeXhrText, parseXhrJson) {
    const match = matchActivitySubmitEndpoint(xhr?.responseURL || xhr?.__ieltsWbUrl || "");
    if (!match || isActivityBlockedNow()) return;
    let respJson = null;
    if (respType === "json" && isObj(xhr.response)) respJson = xhr.response;
    else if (respType === "" || respType === "text") {
      respJson = typeof parseXhrJson === "function" ? parseXhrJson() : tryParseJson(safeXhrText());
    }
    emitShadowSubmitEvent(match, xhr.__ieltsWbMethod || "GET", xhr.status, xhr.__ieltsWbRequestBody || null, respJson);
  }

  function shadowTapXhrFailure(xhr) {
    const match = matchActivitySubmitEndpoint(xhr?.responseURL || xhr?.__ieltsWbUrl || "");
    if (!match || isActivityBlockedNow()) return;
    emitShadowSubmitEvent(match, xhr.__ieltsWbMethod || "GET", Number(xhr?.status || 0), xhr.__ieltsWbRequestBody || null, null);
  }

  function onActivityMediaEvent(evt, explicitEl) {
    if (!hasPracticeActivityHandler()) return;
    const el = explicitEl || evt?.target;
    if (!el) return;
    if (isEl(el) && upperTag(el) === "VIDEO") return;
    const action = lower(evt?.type || "");
    if (!action || !ACTIVITY_MEDIA_EVENTS.includes(action)) return;
    const round3 = (n) => Math.round(n * 1000) / 1000;
    const rawCur = Number(el.currentTime);
    const curTime = Number.isFinite(rawCur) && rawCur >= 0 ? round3(rawCur) : 0;
    const state = (mediaStateByEl && mediaStateByEl.get(el)) || {
      playing: false,
      spanStartSec: null,
      lastTimeSec: 0,
      lastRate: 1,
      srcHash: "",
      rawSrc: "",
    };
    const clearPendingSeek = () => {
      delete state.seekFromSec;
      delete state.seekSpanStartSec;
      delete state.seekWasPlaying;
      delete state.seekSpanRate;
    };
    const computeSrcHash = (rawSrc) => {
      if (!rawSrc) return "";
      if (rawSrc === state.rawSrc && state.srcHash) return state.srcHash;
      return fnv1aHex(sanitizeActivityUrl(rawSrc) || rawSrc);
    };
    const applySourceIfChanged = (rawSrc) => {
      if (!rawSrc) return "";
      if (rawSrc === state.rawSrc && state.srcHash) return state.srcHash;
      const nextHash = fnv1aHex(sanitizeActivityUrl(rawSrc) || rawSrc);
      if (nextHash) {
        if (state.srcHash && nextHash !== state.srcHash) {
          state.playing = false;
          state.spanStartSec = null;
          state.lastTimeSec = 0;
          clearPendingSeek();
        }
        state.srcHash = nextHash;
        state.rawSrc = rawSrc;
      }
      return nextHash;
    };
    if (action === "emptied") {
      const rawRate = Number(el.playbackRate);
      const rate = Number.isFinite(rawRate) && rawRate > 0 ? round3(rawRate) : 1;
      const rawSrc = strVal(el.currentSrc || el.src);
      state.playing = false;
      state.spanStartSec = null;
      state.lastTimeSec = 0;
      state.lastRate = rate;
      state.srcHash = computeSrcHash(rawSrc);
      state.rawSrc = rawSrc;
      clearPendingSeek();
      mediaStateByEl?.set(el, state);
      return;
    }
    if (action === "loadstart") {
      const rawRate = Number(el.playbackRate);
      const rate = Number.isFinite(rawRate) && rawRate > 0 ? round3(rawRate) : 1;
      const rawSrc = strVal(el.currentSrc || el.src);
      const nextHash = computeSrcHash(rawSrc);
      const isSourceChange = Boolean(nextHash && state.srcHash && nextHash !== state.srcHash);
      if (!state.playing || el.paused !== false || isSourceChange) {
        state.playing = false;
        state.spanStartSec = null;
        state.lastTimeSec = 0;
        clearPendingSeek();
        state.srcHash = nextHash;
        state.rawSrc = rawSrc;
      } else if (nextHash) {
        state.srcHash = nextHash;
        state.rawSrc = rawSrc;
      }
      state.lastRate = rate;
      mediaStateByEl?.set(el, state);
      return;
    }
    if (action === "timeupdate") {
      const fastRawSrc = strVal(el.currentSrc || el.src);
      if (fastRawSrc && fastRawSrc !== state.rawSrc) {
        applySourceIfChanged(fastRawSrc);
      }
      if (Number.isFinite(rawCur) && rawCur >= 0 && state.seekFromSec === undefined) {
        state.lastTimeSec = curTime;
      }
      mediaStateByEl?.set(el, state);
      return;
    }
    if (action === "seeking") {
      const fastRawSrc = strVal(el.currentSrc || el.src);
      if (fastRawSrc && fastRawSrc !== state.rawSrc) {
        applySourceIfChanged(fastRawSrc);
      }
      if (state.seekFromSec === undefined) {
        state.seekFromSec = state.lastTimeSec;
        state.seekSpanStartSec = state.playing ? state.spanStartSec : null;
        state.seekWasPlaying = Boolean(state.playing);
        state.seekSpanRate = state.lastRate;
      }
      mediaStateByEl?.set(el, state);
      return;
    }
    if (isActivityBlockedNow() || (isEl(el) && isSensitiveElement(el))) {
      if (action === "seeked") {
        clearPendingSeek();
        state.lastTimeSec = curTime;
        if (state.playing) state.spanStartSec = curTime;
        mediaStateByEl?.set(el, state);
      }
      return;
    }
    const rawDur = Number(el.duration);
    const duration = Number.isFinite(rawDur) && rawDur > 0 ? round3(rawDur) : null;
    const rawRate = Number(el.playbackRate);
    const rate = Number.isFinite(rawRate) && rawRate > 0 ? round3(rawRate) : 1;
    const rawSrc = strVal(el.currentSrc || el.src || el.getAttribute?.("src"));
    const srcHash = applySourceIfChanged(rawSrc);
    const hasPendingSeek = state.seekFromSec !== undefined;
    let startSec = curTime;
    let endSec = curTime;
    const payload = {
      action,
      start_sec: startSec,
      end_sec: endSec,
      duration_sec: duration,
      playback_rate: rate,
      src_hash: srcHash,
    };
    if (action === "play") {
      payload.was_playing = false;
      state.playing = true;
      state.spanStartSec = curTime;
      if (!hasPendingSeek) state.lastTimeSec = curTime;
      state.lastRate = rate;
    } else if (action === "pause") {
      const wasPlaying = Boolean(state.playing);
      payload.was_playing = wasPlaying;
      if (hasPendingSeek) {
        const preSpanStart = state.seekSpanStartSec !== undefined ? state.seekSpanStartSec : null;
        const preSpanRate = state.seekSpanRate !== undefined ? state.seekSpanRate : state.lastRate;
        startSec = preSpanStart !== null ? preSpanStart : state.seekFromSec;
        endSec = state.seekFromSec;
        if (wasPlaying && preSpanStart !== null && endSec > preSpanStart) {
          payload.span_start_sec = preSpanStart;
          payload.span_end_sec = endSec;
          payload.span_rate = preSpanRate;
        }
        state.seekSpanStartSec = null;
        state.seekWasPlaying = false;
      } else {
        startSec = state.spanStartSec !== null ? state.spanStartSec : state.lastTimeSec;
        endSec = curTime;
        state.lastTimeSec = curTime;
      }
      state.playing = false;
      state.spanStartSec = null;
      state.lastRate = rate;
    } else if (action === "ended") {
      const wasPlaying = Boolean(state.playing);
      payload.was_playing = wasPlaying;
      if (hasPendingSeek) {
        const preSpanStart = state.seekSpanStartSec !== undefined ? state.seekSpanStartSec : null;
        const preSpanRate = state.seekSpanRate !== undefined ? state.seekSpanRate : state.lastRate;
        startSec = preSpanStart !== null ? preSpanStart : state.seekFromSec;
        endSec = state.seekFromSec;
        if (wasPlaying && preSpanStart !== null && endSec > preSpanStart) {
          payload.span_start_sec = preSpanStart;
          payload.span_end_sec = endSec;
          payload.span_rate = preSpanRate;
        }
        state.seekSpanStartSec = null;
        state.seekWasPlaying = false;
      } else {
        startSec = state.spanStartSec !== null ? state.spanStartSec : state.lastTimeSec;
        endSec = curTime > 0 ? curTime : (duration ?? state.lastTimeSec);
        state.lastTimeSec = endSec;
      }
      state.playing = false;
      state.spanStartSec = null;
      state.lastRate = rate;
    } else if (action === "seeked") {
      const wasPlaying = state.seekWasPlaying !== undefined ? state.seekWasPlaying : Boolean(state.playing);
      const preSpanStart = state.seekSpanStartSec !== undefined ? state.seekSpanStartSec : (wasPlaying ? state.spanStartSec : null);
      const preSpanRate = state.seekSpanRate !== undefined ? state.seekSpanRate : state.lastRate;
      startSec = state.seekFromSec !== undefined ? state.seekFromSec : state.lastTimeSec;
      endSec = curTime;
      clearPendingSeek();
      payload.was_playing = wasPlaying;
      if (wasPlaying && preSpanStart !== null && startSec > preSpanStart) {
        payload.span_start_sec = preSpanStart;
        payload.span_end_sec = startSec;
        payload.span_rate = preSpanRate;
      }
      state.lastTimeSec = curTime;
      if (state.playing) state.spanStartSec = curTime;
    } else if (action === "ratechange") {
      const prevRate = state.lastRate;
      const wasPlaying = Boolean(state.playing);
      payload.from_rate = prevRate;
      payload.was_playing = wasPlaying;
      if (hasPendingSeek) {
        const preSpanStart = state.seekSpanStartSec !== undefined ? state.seekSpanStartSec : null;
        const preSpanRate = state.seekSpanRate !== undefined ? state.seekSpanRate : prevRate;
        startSec = preSpanStart !== null ? preSpanStart : state.seekFromSec;
        endSec = state.seekFromSec;
        if (wasPlaying && preSpanStart !== null && endSec > preSpanStart) {
          payload.span_start_sec = preSpanStart;
          payload.span_end_sec = endSec;
          payload.span_rate = preSpanRate;
        }
        state.seekSpanStartSec = null;
      } else {
        startSec = state.spanStartSec !== null ? state.spanStartSec : curTime;
        endSec = curTime;
        if (wasPlaying && endSec > startSec) {
          payload.span_start_sec = startSec;
          payload.span_end_sec = endSec;
          payload.span_rate = prevRate;
        }
        state.lastTimeSec = curTime;
      }
      state.lastRate = rate;
      if (state.playing) state.spanStartSec = curTime;
    }
    payload.start_sec = startSec;
    payload.end_sec = endSec;
    mediaStateByEl?.set(el, state);
    enqueueActivityEvent(
      buildActivityEvent("web_audio", isEl(el) ? el : null, payload, { targetOpts: { fallbackTag: "audio", includeLabel: false } }),
      false
    );
  }

  function attachActivityAudioInstanceListeners(inst) {
    if (!inst || typeof inst.addEventListener !== "function" || inst.__ieltsWbActivityAudioBound) return;
    tryRun(() => {
      Object.defineProperty(inst, "__ieltsWbActivityAudioBound", { value: true, enumerable: false, configurable: true });
    });
    if (!inst.__ieltsWbActivityAudioBound) inst.__ieltsWbActivityAudioBound = true;
    for (const evType of ACTIVITY_MEDIA_EVENTS) {
      inst.addEventListener(evType, (evt) => {
        if (inst.isConnected === true) return;
        safeRun(() => onActivityMediaEvent(evt || { type: evType, target: inst }, inst), "activity_audio_inst");
      }, { passive: true });
    }
  }

  function recordActivityRouteChange(prevHref, nextHref, navTrigger) {
    const rawNext = String(nextHref || safeHref() || "");
    const sanitizedNext = sanitizeActivityUrl(rawNext);
    const rawPrev = prevHref || lastActivityHref;
    const sanitizedPrev = isActivityBlockedRoute(rawPrev) ? "" : sanitizeActivityUrl(rawPrev);
    if (!sanitizedNext || sanitizedNext === lastActivityHref) return;
    if (hasPracticeActivityHandler() && !isActivityBlockedRoute(prevHref || lastActivityHref)) {
      flushPendingInputsAndDraftForLeave(prevHref || lastActivityHref, "route_leave");
    }
    lastActivityHref = sanitizedNext;
    invalidateLoginOverlayCache();
    if (!hasPracticeActivityHandler()) return;
    if (isActivityBlockedNow(rawNext)) {
      flushActivityQueue();
      return;
    }
    enqueueActivityEvent(
      buildActivityEvent("web_route", null, {
        prev_url: sanitizedPrev,
        next_url: sanitizedNext,
        trigger: String(navTrigger || "route_change"),
      }, { href: rawNext }),
      true
    );
  }

  function installPracticeActivityCollectors() {
    lastActivityHref = sanitizeActivityUrl(safeHref());
    tryRun(() => {
      window.addEventListener?.("click", (evt) => safeRun(() => onActivityClick(evt), "activity_click"), { capture: true, passive: true });
      window.addEventListener?.("input", (evt) => safeRun(() => onActivityInput(evt), "activity_input"), { capture: true, passive: true });
      window.addEventListener?.("change", (evt) => safeRun(() => onActivityChange(evt), "activity_change"), { capture: true, passive: true });
      window.addEventListener?.("blur", (evt) => safeRun(() => onActivityBlur(evt), "activity_blur"), { capture: true, passive: true });
      window.addEventListener?.("compositionstart", (evt) => safeRun(() => onActivityCompositionStart(evt), "activity_comp_start"), { capture: true, passive: true });
      window.addEventListener?.("compositionend", (evt) => safeRun(() => onActivityCompositionEnd(evt), "activity_comp_end"), { capture: true, passive: true });
      window.addEventListener?.("submit", (evt) => safeRun(() => onActivityFormSubmit(evt), "activity_submit"), { capture: true, passive: true });
      const d = doc();
      if (typeof d?.addEventListener === "function") {
        for (const evType of ACTIVITY_MEDIA_EVENTS) {
          d.addEventListener(evType, (evt) => safeRun(() => onActivityMediaEvent(evt), "activity_media"), { capture: true, passive: true });
        }
      }
      if (hasPracticeActivityHandler()) {
        subscribeObserver(bodyPortalSubscribers, "activity_login_overlay", invalidateLoginOverlayCache);
        if (typeof d?.addEventListener === "function") {
          d.addEventListener("DOMContentLoaded", () => {
            invalidateLoginOverlayCache();
            syncSharedMutationObserver();
          }, { once: true });
        }
        isLoginOverlayPresent();
      }
    }, undefined, "activity_install");
  }

  if (isKoolearnOrigin) {
    installPassiveMediaObservers();
    installLiveSelectionListeners();
    scheduleHighlightRestoreForCurrentPage();
    installLifecycleListeners();
    installPracticeActivityCollectors();
  }

  const serializeCacheEntry = (e) => ({
    url: e.url, method: e.method, status: e.status, timestamp: e.timestamp, body: e.body,
    ...(e.request_body ? { request_body: e.request_body } : {}),
    ...(e.__passageKey ? { passage_key: e.__passageKey } : {}),
    ...(e.__requestPassageKey ? { request_passage_key: e.__requestPassageKey } : {}),
    ...(e.__entityId ? { entity_id: e.__entityId } : {}),
    ...(e.__resultId ? { result_id: e.__resultId } : {}),
  });

  const getCachedResponses = () => networkCache.map(serializeCacheEntry);

  function getPinnedEntriesRaw(excludeSeqs) {
    const ctx = buildCurrentRouteContext(safeHref());
    if (!ctx || ctx.isCatalog) return [];
    const seenSeq = new Set(excludeSeqs || []);
    const collected = [];
    forEachRoutePinnedEntry(ctx, (entry) => {
      seenSeq.add(entry.__seq);
      collected.push(entry);
    }, { checkPart23: true, includeResultId2: true, skipEntry: (e) => seenSeq.has(e.__seq) });
    return collected.sort((a, b) => (a.__seq || 0) - (b.__seq || 0));
  }

  const getPinnedResponses = (excludeSeqs) => getPinnedEntriesRaw(excludeSeqs).map(serializeCacheEntry);

  function buildIdentityHints(sourceUrl, pageTitle, skillHint, dom, routeCtx, compatibleEntries, cov) {
    const parsedPage = resolveUrl(sourceUrl);
    const segToSkill = { listen: "listening", read: "reading", write: "writing", speak: "speaking" };
    let skill = skillHint && skillHint !== "unknown" ? skillHint : "";
    if (!skill && routeCtx?.skillSeg && segToSkill[routeCtx.skillSeg]) skill = segToSkill[routeCtx.skillSeg];
    if (!skill) {
      const entrySkills = new Set();
      for (const e of asArr(compatibleEntries)) {
        const seg = getEntryMeta(e)?.skillSeg;
        if (seg && segToSkill[seg]) entrySkills.add(segToSkill[seg]);
      }
      skill = entrySkills.size === 1 ? Array.from(entrySkills)[0] : "unknown";
    }

    const hostNormalized = parsedPage ? canonicalPracticeHost(parsedPage.hostname) : "";
    const canonicalUrl = canonicalRouteUrl(sourceUrl);
    const firstSpk = dom?.next_data_speaking_list?.[0] || null;
    const isMock = Boolean(
      routeCtx?.isMockMulti ||
      isMockMultiPath(normPathOf(sourceUrl)) ||
      asArr(compatibleEntries).some((e) => lower(e?.url).includes("getmockreport"))
    );

    let entityId = isValidEntity(routeCtx?.entityId) ? routeCtx.entityId : "";
    if (!entityId && skill === "speaking") {
      entityId = (isValidEntity(routeCtx?.labelId) && routeCtx.labelId) ||
        (firstSpk && normalizeEntityToken(firstSpk.id || firstSpk.parentQuestionCode || firstSpk.serialNumber || "")) || "";
    }
    if (!entityId) {
      for (let i = compatibleEntries.length - 1; i >= 0 && !entityId; i -= 1) {
        const e = compatibleEntries[i];
        const meta = getEntryMeta(e);
        const cand = skill === "writing"
          ? firstToken(["questionId", "question_id"], e?.request_body, e?.body) || normalizeEntityToken(e?.__entityId || meta?.entityId || "")
          : normalizeEntityToken(e?.__entityId || meta?.entityId || "") || firstToken(ENTITY_ID_KEYS, e?.body);
        if (isValidEntity(cand)) entityId = cand;
      }
    }

    const writingFpRe = /(?:saveusernote|getusernotelist|getlastusernote|mywriteanswer|writing\/report|writemodelessay|getmockreport|\/write\/|\/writing\/)/;
    let resultId = routeCtx?.resultId || "";
    if (!resultId && parsedPage) {
      const reportMatch = String(parsedPage.pathname || "").match(RE_WRITE_PATH_REPORT);
      if (reportMatch?.[1] && isValidEntity(normalizeEntityToken(reportMatch[1]))) resultId = normalizeEntityToken(reportMatch[1]);
    }
    if (!resultId) {
      for (let i = compatibleEntries.length - 1; i >= 0 && !resultId; i -= 1) {
        const e = compatibleEntries[i];
        const eu = lower(e?.url);
        if ((skill === "writing" || skill === "speaking") && (eu.includes("gettestresultinfobyresultid") || eu.includes("listtestresult"))) continue;
        if (skill === "writing" && !isMock && !writingFpRe.test(eu)) continue;
        const cand = entryRid(e) || normalizeEntityToken(extractIdFromObject(e?.body, RESULT_ID_KEYS) || qParamOf(e?.url, RESULT_ID_KEYS));
        if (isValidEntity(cand)) resultId = cand;
      }
    }

    let resultId2 = routeCtx?.resultId2 || "";
    if (!resultId2 && skill === "speaking") {
      for (let i = compatibleEntries.length - 1; i >= 0 && !resultId2; i -= 1) {
        const cand = entryRid(compatibleEntries[i]);
        if (isValidEntity(cand) && cand !== resultId) resultId2 = cand;
      }
    }

    let writingNoteId = "";
    if (skill === "writing") {
      for (let i = compatibleEntries.length - 1; i >= 0 && !writingNoteId; i -= 1) {
        const e = compatibleEntries[i];
        const explicitNote = normalizeEntityToken(extractIdFromObject(e?.body, ["writingNoteId", "writing_note_id"]));
        if (isValidEntity(explicitNote)) { writingNoteId = explicitNote; break; }
        if (isWritingReadUrl(lower(e?.url), true) && isObj(e?.body)) {
          const bestRec = selectBestWritingRecord(extractWritingRecordsFromBody(e.body));
          if (bestRec && !isNumStatus(bestRec.status, 0)) {
            const recNote = normalizeEntityToken(bestRec.writingNoteId || bestRec.writing_note_id || bestRec.id || "");
            if (isValidEntity(recNote)) writingNoteId = recNote;
          }
        }
      }
    }

    const taskType = skill === "writing" ? inferWritingTaskType(parsedPage, dom, compatibleEntries) : "";

    let partKeys = asArr(cov?.partKeys).slice();
    if (!partKeys.length && skill === "speaking") {
      const spkParts = new Set();
      for (const item of asArr(dom?.next_data_speaking_list)) {
        const tok = extractPartTokenFromObject(item, "");
        if (tok) spkParts.add(tok);
      }
      if (!spkParts.size && (routeCtx?.isSpeakPart23 || lower(dom?.next_data_hint?.query?.type) === "part23")) {
        spkParts.add("part:2"); spkParts.add("part:3");
      }
      partKeys = Array.from(spkParts).sort();
    }

    let serialNumber = cleanText(routeCtx?.serialNumber || "");
    if (!serialNumber) {
      for (let i = compatibleEntries.length - 1; i >= 0 && !serialNumber; i -= 1) {
        const s = cleanText(getEntryMeta(compatibleEntries[i])?.serialNumber || "");
        if (s) serialNumber = s;
      }
    }
    if (!serialNumber) {
      serialNumber = cleanText(
        dom?.next_data_question?.serialNumber || firstSpk?.parentQuestionCode || firstSpk?.serialNumber || ""
      );
    }

    const titleCol = makeUniqueCollector(8);
    const addTitle = (raw) => {
      const cleaned = cleanSourceTestTitle(raw || "");
      if (cleaned) titleCol.add(lower(cleaned), cleaned);
    };
    addTitle(dom?.title);
    const sticky = routeCtx?.key ? stickyMetaByKey.get(routeCtx.key) : null;
    if (sticky) {
      addTitle(sticky.fullName);
      addTitle(combineTreeAndQuestionName(sticky.treeName, sticky.questionName));
    }
    for (let i = compatibleEntries.length - 1; i >= 0; i -= 1) {
      const m = getEntryMeta(compatibleEntries[i]);
      if (!m) continue;
      addTitle(m.fullName);
      addTitle(combineTreeAndQuestionName(m.treeName, m.questionName));
      addTitle(m.questionName);
    }
    if (isObj(dom?.next_data_question)) {
      addTitle(dom.next_data_question.ieltsName);
      addTitle(dom.next_data_question.paperName);
      addTitle(dom.next_data_question.questionName);
    }
    if (firstSpk) {
      addTitle(firstSpk.ieltsName);
      addTitle(firstSpk.questionName);
    }
    for (const h of asArr(dom?.headings).slice(0, 2)) addTitle(h);
    addTitle(pageTitle);

    return {
      skill,
      canonical_url: canonicalUrl,
      host_normalized: hostNormalized,
      entity_id: entityId,
      result_id: resultId,
      result_id_2: resultId2,
      writing_note_id: writingNoteId,
      is_mock: isMock,
      task_type: taskType,
      part_keys: partKeys,
      serial_number: serialNumber,
      title_candidates: titleCol.items,
    };
  }

  function captureWithMetrics() {
    const captureStartMs = safePerfNow();
    const sourceUrl = safeHref();
    const pageTitle = tryRun(() => cleanText(doc()?.title || ""), "", "capture_page_title");
    const dom = extractDom();
    const skillHint = inferSkillHint(sourceUrl, pageTitle, dom.headings);
    const routeCtx = buildCurrentRouteContext(sourceUrl);
    const filteredNetworkRaw = networkCache.filter((e) => isNetworkEntryCompatibleWithRoute(e, skillHint, routeCtx));
    const pinnedRaw = getPinnedEntriesRaw(filteredNetworkRaw.map((e) => e.__seq));
    const pinnedResponses = pinnedRaw.map(serializeCacheEntry);
    const networkResponses = filteredNetworkRaw.map(serializeCacheEntry);
    const allRawForFp = pinnedRaw.concat(filteredNetworkRaw).sort((a, b) => (a.__seq || 0) - (b.__seq || 0));

    const ssrResult = extractCurrentNextDataResult(sourceUrl);
    if (ssrResult && !hasCachedResultResponse(route.enteredSeq)) {
      const ssrSpec = ssrResult.kind === "objective"
        ? ["getTestResultInfoByResultId", "testResultId", ssrResult.resultObj || ssrResult.resultList]
        : ssrResult.kind === "writing" && !dom?.writing?.essay_text ? ["writing/report", "reportId", ssrResult.record] : null;
      if (ssrSpec) {
        const origin = resolveUrl(sourceUrl)?.origin || "https://liuxue.koolearn.com";
        const [path, queryKey, data] = ssrSpec;
        const ssrEntry = {
          __seq: nextSequence, __passageKey: routeCtx.key || "", __requestPassageKey: routeCtx.key || "",
          __entityId: routeCtx.entityId || "", __resultId: routeCtx.resultId || "",
          url: `${origin}/__next_data__/${path}${routeCtx.resultId ? `?${queryKey}=${encodeURIComponent(routeCtx.resultId)}` : ""}`,
          method: "SSR", status: 200, timestamp: new Date().toISOString(), body: { code: 0, data },
        };
        pinnedResponses.push(serializeCacheEntry(ssrEntry));
        allRawForFp.push(ssrEntry);
      }
    }

    const sourceFingerprint = computeSourceFingerprint(sourceUrl, skillHint, dom, allRawForFp);
    const payload = {
      source_url: sourceUrl, page_title: pageTitle, skill_hint: skillHint, source_fingerprint: sourceFingerprint,
      route_context: {
        passage_key: routeCtx.key, entity_id: routeCtx.entityId, result_id: routeCtx.resultId,
        result_id_2: routeCtx.resultId2,
        label_id: routeCtx.labelId, skill_seg: routeCtx.skillSeg, serial_number: routeCtx.serialNumber,
      },
      dom, network_cache: networkResponses, pinned_cache: pinnedResponses,
    };
    const cov = computeLoadedQuestionCoverage(payload);
    payload.identity_hints = buildIdentityHints(sourceUrl, pageTitle, skillHint, dom, routeCtx, allRawForFp, cov);
    const tier = computeCompletenessTier(payload);
    payload.bridge_telemetry = makeBaseTelemetry(route.triggerSource || "manual_capture", {
      js_retries: sourceFingerprint ? incompleteRetryCountByFp.get(sourceFingerprint) || 0 : 0,
      completeness_tier: tier,
      js_capture_ms: roundMs(safePerfNow() - captureStartMs),
    });
    return { payload, cov, tier };
  }

  function capture() {
    return captureWithMetrics().payload;
  }

  if (isKoolearnOrigin) {
    window.__ieltsWorkbenchBridge = {
      __installed: true,
      __mode: "full",
      getCachedResponses, getPinnedResponses, getCacheStats, pruneMemoryCaches,
      capture,
      syncRouteFromHost,
      notifyAutoCaptureResult, resetFingerprint, retryAutoCapture,
      extractSelectionClip, extractSelectionFromDOM,
      highlightCurrentSelection, removeHighlightsInCurrentSelection, clearPageHighlights,
      getPageHighlightState, renderHighlights,
      detectLoginState, checkLoginState, armLoginWatch,
      flushPracticeActivity,
    };
  } else if (isAuthSignalOrigin) {
    window.__ieltsWorkbenchBridge = {
      __installed: true,
      __mode: "auth_only",
      getCachedResponses: () => [],
      getPinnedResponses: () => [],
      notifyAutoCaptureResult: () => {},
      resetFingerprint: () => {},
      retryAutoCapture: () => false,
      detectLoginState, checkLoginState, armLoginWatch,
      flushPracticeActivity,
    };
  } else {
    window.__ieltsWorkbenchBridge = {
      __installed: true,
      __mode: "disabled",
      getCachedResponses: () => [],
      getPinnedResponses: () => [],
      notifyAutoCaptureResult: () => {},
      resetFingerprint: () => {},
      retryAutoCapture: () => false,
      detectLoginState: () => makeLoginResult(null, "unknown", "none", "non_koolearn", "non_koolearn"),
    };
  }
})();
