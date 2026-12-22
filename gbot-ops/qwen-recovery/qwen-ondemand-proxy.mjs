#!/usr/bin/env node
// Demand-driven front door for the local Qwen4 NInfer engine.
//
// Discovery/health endpoints stay responsive with the model unloaded so
// OmniRoute, OpenCode and watchdogs never wake the GPU. The first inference
// request starts NInfer on a private loopback port; after the configured idle
// window with no in-flight requests the engine process is terminated.
import http from "node:http";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const LISTEN_HOST = process.env.QWEN_PROXY_HOST ?? "127.0.0.1";
const LISTEN_PORT = Number(process.env.QWEN_PROXY_PORT ?? 9931);
const ENGINE_HOST = process.env.QWEN_ENGINE_HOST ?? "127.0.0.1";
const ENGINE_PORT = Number(process.env.QWEN_ENGINE_PORT ?? 9933);
const IDLE_MS = Math.max(1000, Number(process.env.QWEN_IDLE_MS ?? 300000));
const START_TIMEOUT_MS = Math.max(10000, Number(process.env.QWEN_START_TIMEOUT_MS ?? 180000));
const EXE =
  process.env.QWEN_EXE ??
  "D:\\LLM-Models\\qwen4-35b-a3b-obliterated\\tools\\runtime-e98053\\ninfer-windows-x64-cuda12.9-sm70-75-80-86-89-e98053ac2687\\ninfer-serve.exe";
const PRESET = process.env.QWEN_PRESET ?? path.join(HERE, "models.ini");
const LOG_DIR = process.env.QWEN_LOG_DIR ?? path.join(os.homedir(), ".omniroute", "logs");
const ENGINE_LOG = path.join(LOG_DIR, `qwen-engine-${ENGINE_PORT}.log`);
const ENGINE_ERR = path.join(LOG_DIR, `qwen-engine-${ENGINE_PORT}.err`);

const MODEL_ID = "qwen4-35b-a3b-obliterated";
const NINFER_VERSION = "2026-12-04.4+e98053a";
const MODEL_PATH = "D:/LLM-Models/qwen4-35b-a3b-obliterated/text-vision-mtp.ninfer";
const NGRAM_TABLE = "D:/LLM-Models/qwen4-35b-a3b-obliterated/ngram-iq4-nl.ninfer";

// Discovery payload mirrors the live NInfer catalogue so model syncs keep the
// vision/context metadata without starting the engine.
const MODELS_RESPONSE = {
  data: [
    {
      architecture: { input_modalities: ["text", "image", "video"], output_modalities: ["text"] },
      context_length: 32768,
      context_window: 32768,
      created: 1797976345,
      id: MODEL_ID,
      max_model_len: 32768,
      meta: {
        ftype: "bf16+fp32+gguf_iq4_xs+gguf_q4_k+gguf_q5_k+gguf_q6_k+gguf_q8_0+int32",
        n_ctx: 32768,
        n_ctx_train: 1048576,
        n_embd: 2048,
        n_params: 36611373680,
        n_vocab: 248320,
        size: 21934478304,
      },
      modalities: { vision: true },
      object: "model",
      owned_by: "ninfer",
      status: {
        args: [
          "--ngram-table",
          NGRAM_TABLE,
          "--ngram-residency",
          "disk",
          "--max-context",
          "32768",
          "--kv-capacity",
          "32768",
          "--max-concurrency",
          "2",
          "--kv-dtype",
          "int8",
          "--vision",
          "--vision-residency",
          "resident",
          "--spec",
          "mtp",
          "--draft-tokens",
          "2",
          "--host",
          ENGINE_HOST,
          "--port",
          String(ENGINE_PORT),
          "--recover-invariant-failures",
        ],
        value: "loaded",
      },
    },
  ],
  object: "list",
};

const PROPS_RESPONSE = {
  build_info: `ninfer ${NINFER_VERSION} (nvcc 12.9.86, 70 75 80 86 89)`,
  cors_proxy_enabled: false,
  default_generation_settings: {
    n_ctx: 32768,
    params: {
      frequency_penalty: 0.0,
      max_tokens: -1,
      min_p: 0.0,
      n_predict: -1,
      presence_penalty: 0.0,
      seed: -1,
      temperature: 1.0,
      top_k: 20,
      top_p: 0.949999988079071,
    },
    speculative: true,
  },
  endpoint_metrics: true,
  endpoint_props: true,
  endpoint_slots: true,
  is_sleeping: false,
  modalities: { audio: false, vision: true },
  model_alias: MODEL_ID,
  model_path: MODEL_PATH,
  total_slots: 2,
};

const INFERENCE_PATHS = new Set([
  "/v1/chat/completions",
  "/v1/completions",
  "/v1/responses",
  "/v1/messages",
  "/v1/embeddings",
  "/completion",
]);

let engineProc = null;
let engineReady = false;
let startPromise = null;
let stopPromise = null;
let idleTimer = null;
let activeRequests = 0;
let shuttingDown = false;

function log(message) {
  process.stderr.write(`[${new Date().toISOString()}] ${message}\n`);
}

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function clearIdleTimer() {
  if (idleTimer) {
    clearTimeout(idleTimer);
    idleTimer = null;
  }
}

function scheduleIdleStop() {
  clearIdleTimer();
  if (activeRequests > 0 || !engineProc || !engineReady || shuttingDown) return;
  idleTimer = setTimeout(() => {
    idleTimer = null;
    if (activeRequests === 0 && engineProc) {
      void stopEngine(`idle for ${Math.round(IDLE_MS / 1000)}s`).catch((error) => {
        log(`idle stop failed: ${error.message}`);
      });
    }
  }, IDLE_MS);
  idleTimer.unref?.();
}

function beginRequest() {
  activeRequests += 1;
  clearIdleTimer();
}

function endRequest() {
  activeRequests = Math.max(0, activeRequests - 1);
  if (activeRequests === 0) scheduleIdleStop();
}

function probeEngineHealth() {
  return new Promise((resolve) => {
    const request = http.get(
      { host: ENGINE_HOST, port: ENGINE_PORT, path: "/health", timeout: 1500 },
      (response) => {
        response.resume();
        resolve(response.statusCode === 200);
      },
    );
    request.on("timeout", () => {
      request.destroy();
      resolve(false);
    });
    request.on("error", () => resolve(false));
  });
}

function terminateChild(child) {
  return new Promise((resolve) => {
    if (!child || child.exitCode !== null || child.killed || !child.pid) {
      resolve();
      return;
    }
    let settled = false;
    let forceTimer;
    let giveUpTimer;
    const finish = () => {
      if (settled) return;
      settled = true;
      if (forceTimer) clearTimeout(forceTimer);
      if (giveUpTimer) clearTimeout(giveUpTimer);
      resolve();
    };
    child.once("exit", finish);
    try {
      child.kill();
    } catch {
      // Fall through to the forced taskkill below if it is still alive.
    }
    forceTimer = setTimeout(() => {
      if (settled || child.exitCode !== null) return;
      try {
        spawnSync("taskkill", ["/pid", String(child.pid), "/t", "/f"], {
          windowsHide: true,
          stdio: "ignore",
        });
      } catch {
        // Best effort only.
      }
    }, 5000);
    giveUpTimer = setTimeout(finish, 12000);
  });
}

async function startEngineAndWait() {
  clearIdleTimer();
  if (engineProc && engineReady) return;
  if (shuttingDown) throw new Error("proxy is shutting down");
  if (!fs.existsSync(EXE)) throw new Error(`Qwen engine executable not found: ${EXE}`);
  if (!fs.existsSync(PRESET)) throw new Error(`Qwen preset not found: ${PRESET}`);

  fs.mkdirSync(LOG_DIR, { recursive: true });
  const outFd = fs.openSync(ENGINE_LOG, "a");
  const errFd = fs.openSync(ENGINE_ERR, "a");
  let child;
  try {
    const args = [
      "--models-preset",
      PRESET,
      "--host",
      ENGINE_HOST,
      "--port",
      String(ENGINE_PORT),
      // The proxy owns shutdown; a higher internal unload timeout only acts as
      // a safety net if the proxy itself is ever killed.
      "--unload-idle-seconds",
      String(Math.ceil(IDLE_MS / 1000) + 60),
      "--recover-invariant-failures",
    ];
    log(`starting engine on http://${ENGINE_HOST}:${ENGINE_PORT}`);
    child = spawn(EXE, args, {
      stdio: ["ignore", outFd, errFd],
      windowsHide: true,
    });
  } finally {
    fs.closeSync(outFd);
    fs.closeSync(errFd);
  }

  engineProc = child;
  engineReady = false;
  let spawnFailure = null;
  child.once("error", (error) => {
    spawnFailure = error;
    log(`engine process error: ${error.message}`);
  });
  child.once("exit", (code, signal) => {
    log(`engine exited (code=${code}, signal=${signal}, pid=${child.pid ?? "unknown"})`);
    if (engineProc === child) {
      engineProc = null;
      engineReady = false;
    }
  });

  try {
    const deadline = Date.now() + START_TIMEOUT_MS;
    while (true) {
      if (spawnFailure) throw spawnFailure;
      if (child.exitCode !== null) {
        throw new Error(`engine exited during startup with code ${child.exitCode}; see ${ENGINE_ERR}`);
      }
      if (await probeEngineHealth()) break;
      if (Date.now() >= deadline) {
        throw new Error(`engine did not become ready within ${START_TIMEOUT_MS} ms; see ${ENGINE_ERR}`);
      }
      await delay(250);
    }
    if (spawnFailure) throw spawnFailure;
    if (child.exitCode !== null || engineProc !== child) {
      throw new Error(`engine exited during startup; see ${ENGINE_ERR}`);
    }
    engineReady = true;
    log(`engine ready (pid ${child.pid})`);
    if (activeRequests === 0) scheduleIdleStop();
  } catch (error) {
    log(`engine startup failed: ${error.message}`);
    if (engineProc === child) {
      engineProc = null;
      engineReady = false;
    }
    if (child.exitCode === null) await terminateChild(child);
    throw error;
  }
}

async function ensureEngine() {
  if (stopPromise) await stopPromise;
  if (engineProc && engineReady) return;
  if (startPromise) return startPromise;
  startPromise = startEngineAndWait().finally(() => {
    startPromise = null;
  });
  return startPromise;
}

function stopEngine(reason) {
  clearIdleTimer();
  if (!engineProc) return Promise.resolve();
  if (stopPromise) return stopPromise;
  const child = engineProc;
  log(`stopping engine (${reason}, pid ${child.pid ?? "unknown"})`);
  engineProc = null;
  engineReady = false;
  stopPromise = (async () => {
    try {
      await terminateChild(child);
      log(`engine stopped (pid ${child.pid ?? "unknown"})`);
    } finally {
      stopPromise = null;
    }
  })();
  return stopPromise;
}

function sendJson(res, status, payload, method = "GET") {
  const body = Buffer.from(JSON.stringify(payload));
  res.writeHead(status, {
    "content-type": "application/json",
    "content-length": body.length,
    "cache-control": "no-store",
  });
  res.end(method === "HEAD" ? undefined : body);
}

function forward(req, res) {
  const target = new URL(req.url ?? "/", `http://${ENGINE_HOST}:${ENGINE_PORT}`);
  const headers = { ...req.headers, host: target.host };
  const upstream = http.request(target, { method: req.method, headers }, (upstreamRes) => {
    res.writeHead(upstreamRes.statusCode ?? 502, upstreamRes.headers);
    res.flushHeaders?.();
    upstreamRes.on("error", (error) => {
      log(`upstream response error: ${error.message}`);
      res.destroy(error);
    });
    upstreamRes.pipe(res);
  });
  upstream.on("error", (error) => {
    log(`upstream request error: ${error.message}`);
    if (!res.headersSent) {
      sendJson(res, 502, {
        error: {
          message: `Local Qwen4 engine request failed: ${error.message}`,
          type: "bad_gateway",
          code: "engine_request_failed",
        },
      });
    } else {
      res.destroy(error);
    }
  });
  res.once("close", () => {
    if (!res.writableEnded) upstream.destroy();
  });
  req.on("error", (error) => upstream.destroy(error));
  req.pipe(upstream);
}

async function handleForward(req, res, mustWakeEngine) {
  let released = false;
  const release = () => {
    if (released) return;
    released = true;
    endRequest();
  };
  res.once("close", release);
  res.once("finish", release);
  beginRequest();
  try {
    if (mustWakeEngine) {
      await ensureEngine();
    } else if (!engineProc || !engineReady) {
      throw new Error("engine is unloaded");
    }
    if (res.destroyed || req.destroyed) return;
    forward(req, res);
  } catch (error) {
    log(`request failed (${req.method} ${req.url}): ${error.message}`);
    if (!res.headersSent) {
      sendJson(res, 503, {
        error: {
          message: `Local Qwen4 engine unavailable: ${error.message}`,
          type: "service_unavailable",
          code: "engine_start_failed",
        },
      });
    } else {
      res.destroy(error);
    }
  }
}

const server = http.createServer(async (req, res) => {
  const method = req.method ?? "GET";
  let pathname = "/";
  try {
    pathname = new URL(req.url ?? "/", "http://localhost").pathname;
  } catch {
    pathname = "/";
  }
  pathname = pathname.replace(/\/+$/, "") || "/";

  if ((method === "GET" || method === "HEAD") && pathname === "/health") {
    sendJson(res, 200, { status: "ok", version: NINFER_VERSION }, method);
    return;
  }
  if ((method === "GET" || method === "HEAD") && (pathname === "/v1/models" || pathname === "/models")) {
    sendJson(res, 200, MODELS_RESPONSE, method);
    return;
  }
  if ((method === "GET" || method === "HEAD") && pathname === "/props") {
    sendJson(res, 200, PROPS_RESPONSE, method);
    return;
  }
  if ((method === "GET" || method === "HEAD") && pathname === "/__qwen/status") {
    sendJson(
      res,
      200,
      {
        ok: true,
        engineRunning: Boolean(engineProc && engineReady),
        enginePid: engineProc?.pid ?? null,
        enginePort: ENGINE_PORT,
        activeRequests,
        idleTimeoutMs: IDLE_MS,
        starting: Boolean(startPromise),
        stopping: Boolean(stopPromise),
      },
      method,
    );
    return;
  }

  const isInference = method === "POST" && INFERENCE_PATHS.has(pathname);
  if (isInference) {
    await handleForward(req, res, true);
    return;
  }
  if (engineProc && engineReady && !stopPromise) {
    await handleForward(req, res, false);
    return;
  }
  sendJson(res, 503, {
    error: {
      message: "Local Qwen4 engine is unloaded; inference requests start it on demand.",
      type: "service_unavailable",
      code: "engine_unloaded",
    },
  });
});

server.requestTimeout = 0;
server.headersTimeout = 60000;
server.keepAliveTimeout = 65000;
server.on("clientError", (error, socket) => {
  log(`client error: ${error.message}`);
  if (socket.writable) socket.end("HTTP/1.1 400 Bad Request\r\n\r\n");
});
let listenAttempts = 0;
function listenForRequests() {
  listenAttempts += 1;
  server.listen(LISTEN_PORT, LISTEN_HOST, () => {
    log(
      `Qwen on-demand proxy on http://${LISTEN_HOST}:${LISTEN_PORT} -> engine ${ENGINE_HOST}:${ENGINE_PORT} (idle ${Math.round(IDLE_MS / 1000)}s)`,
    );
  });
}

server.on("error", (error) => {
  if (error.code === "EADDRINUSE" && listenAttempts < 30) {
    log(`port ${LISTEN_PORT} still busy; retrying in 500ms (attempt ${listenAttempts})`);
    setTimeout(listenForRequests, 500);
    return;
  }
  log(`proxy server error: ${error.message}`);
  process.exit(1);
});
listenForRequests();

async function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  log(`received ${signal}; shutting down`);
  clearIdleTimer();
  server.close();
  try {
    await stopEngine("proxy shutdown");
  } catch (error) {
    log(`shutdown engine cleanup failed: ${error.message}`);
  }
  process.exit(0);
}

process.on("SIGINT", () => void shutdown("SIGINT"));
process.on("SIGTERM", () => void shutdown("SIGTERM"));
process.on("SIGBREAK", () => void shutdown("SIGBREAK"));
process.on("exit", () => {
  if (engineProc && engineProc.exitCode === null) {
    try {
      engineProc.kill();
    } catch {
      // Best effort during process teardown.
    }
  }
});
