// Remote MCP service: the same WhatsApp tools as mcp-server.mjs, over Streamable HTTP
// with OAuth, so a cloud assistant (ChatGPT / Dot) can use the relay on this server
// directly, with no Mac in between.
//
// Listens on 127.0.0.1 only. A reverse proxy or tunnel (Cloudflare) publishes it at the
// https address saved with `whatsapp-relay remote enable <url>`. Without that address
// it does nothing and exits, so installing it is harmless.

import { realpathSync } from "node:fs";
import process from "node:process";
import { pathToFileURL } from "node:url";

import express from "express";
import { mcpAuthRouter, getOAuthProtectedResourceMetadataUrl } from "@modelcontextprotocol/sdk/server/auth/router.js";
import { requireBearerAuth } from "@modelcontextprotocol/sdk/server/auth/middleware/bearerAuth.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";

import { RemoteAuthProvider, approvalPage, loadRemoteConfig } from "./remote-auth.mjs";

const PORT = Number(process.env.WHATSAPP_RELAY_MCP_PORT ?? 47322);
const log = (message) => console.log(`[${new Date().toISOString()}] ${message}`);

export function createApp({ publicUrl, provider = new RemoteAuthProvider(), createServer }) {
  const issuer = new URL(publicUrl);
  const mcpUrl = new URL("/mcp", issuer);

  const app = express();
  app.set("trust proxy", 1); // behind Cloudflare: rate limits key on the real client address
  app.disable("x-powered-by");
  // The approval page must never be framed (clickjacking) or cached.
  app.use((_req, res, next) => {
    res.set({ "X-Frame-Options": "DENY", "Content-Security-Policy": "frame-ancestors 'none'", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" });
    next();
  });

  app.get("/", (_req, res) => res.type("text").send(`WhatsApp Relay MCP. Add ${mcpUrl.href} to your assistant as a connector.\n`));
  app.get("/health", (_req, res) => res.json({ ok: true }));

  app.use(mcpAuthRouter({
    provider,
    issuerUrl: issuer,
    resourceServerUrl: mcpUrl,
    resourceName: "WhatsApp Relay",
    scopesSupported: ["whatsapp"]
  }));

  // The approval form on the page that /authorize shows.
  app.post("/approve", express.urlencoded({ extended: false, limit: "8kb" }), async (req, res) => {
    try {
      const result = await provider.approve(req.body ?? {});
      if (result.redirect) {
        log(`approved client ${req.body.client_id}`);
        return res.redirect(302, result.redirect);
      }
      log(`approval refused: ${result.error}`);
      const client = await provider.clientsStore.getClient(req.body?.client_id);
      if (!client || !result.retry) return res.status(400).type("text").send(result.error);
      res.status(400).type("html").send(approvalPage({
        client,
        params: {
          redirectUri: req.body.redirect_uri,
          codeChallenge: req.body.code_challenge,
          state: req.body.state,
          scopes: req.body.scope ? req.body.scope.split(" ") : [],
          resource: req.body.resource ? new URL(req.body.resource) : undefined
        },
        error: result.error
      }));
    } catch (error) {
      log(`approve failed: ${error.message}`);
      res.status(500).type("text").send("Something went wrong; start again from the assistant.");
    }
  });

  const bearer = requireBearerAuth({
    verifier: provider,
    resourceMetadataUrl: getOAuthProtectedResourceMetadataUrl(mcpUrl)
  });

  // Stateless: a fresh server and transport per request, so restarts and several
  // assistants never trip over a stale session.
  app.post("/mcp", bearer, express.json({ limit: "100mb" }) /* base64 attachments: 64 MB is ~86 MB encoded */, async (req, res) => {
    const server = createServer();
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
    res.on("close", () => {
      transport.close().catch(() => {});
      server.close().catch(() => {});
    });
    try {
      await server.connect(transport);
      await transport.handleRequest(req, res, req.body);
    } catch (error) {
      log(`mcp request failed: ${error.message}`);
      if (!res.headersSent) {
        res.status(500).json({ jsonrpc: "2.0", error: { code: -32603, message: "internal error" }, id: null });
      }
    }
  });
  const notAllowed = (_req, res) =>
    res.status(405).set("Allow", "POST").json({ jsonrpc: "2.0", error: { code: -32000, message: "Method not allowed." }, id: null });
  app.get("/mcp", bearer, notAllowed);
  app.delete("/mcp", bearer, notAllowed);

  return app;
}

async function main() {
  const { publicUrl } = await loadRemoteConfig();
  if (!publicUrl) {
    log("Remote access is off (no public address). Turn it on with: whatsapp-relay remote enable https://...");
    return; // exit 0; systemd restarts it only on failure
  }
  const { createMcpServer } = await import("./mcp-server.mjs");
  const app = createApp({ publicUrl, createServer: () => createMcpServer({ remote: true }) });
  app.listen(PORT, "127.0.0.1", () => log(`Remote MCP on 127.0.0.1:${PORT}, published as ${publicUrl}/mcp`));
}

function startedDirectly() {
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1] ?? "")).href;
  } catch {
    return false;
  }
}
if (startedDirectly()) {
  await main();
}
