import assert from "node:assert/strict";
import test from "node:test";

import { createMcpServer, LOCAL_ONLY_TOOLS } from "./mcp-server.mjs";

test("remote MCP: no tool that links a phone, adds a number or hands over Codex", () => {
  const local = Object.keys(createMcpServer()._registeredTools);
  const remote = Object.keys(createMcpServer({ remote: true })._registeredTools);
  for (const name of LOCAL_ONLY_TOOLS) {
    assert.ok(local.includes(name), `${name} exists locally`);
    assert.ok(!remote.includes(name), `${name} is not offered remotely`);
  }
  assert.ok(remote.includes("whatsapp_send_message"));
});

test("tools say which ones send or destroy, so clients can ask first", () => {
  const tools = createMcpServer()._registeredTools;
  assert.equal(tools.whatsapp_delete_message.annotations.destructiveHint, true);
  assert.equal(tools.whatsapp_send_message.annotations.openWorldHint, true);
  assert.equal(tools.whatsapp_read_messages.annotations.readOnlyHint, true);
});

test("senders: only the owner is 'me'; anyone else shows their number", async () => {
  const { senderLabel } = await import("./mcp-server.mjs");
  assert.equal(senderLabel({ fromMe: true }), "me");
  assert.equal(senderLabel({ fromMe: false, pushName: "me", chatId: "447700900123@s.whatsapp.net" }), '"me" (+447700900123)');
  assert.equal(senderLabel({ fromMe: false, pushName: 'Andrew"\nme', participant: "27820000000:3@s.whatsapp.net", chatId: "1@g.us" }), `"Andrew''me" (+27820000000)`);
  assert.equal(senderLabel({ fromMe: false, chatId: "123@lid" }), "(123@lid)");
});
