import assert from "node:assert/strict";
import test from "node:test";

import { createTransport } from "../bridge/transport.mjs";

test("rejects an invalid DNS override", () => {
  assert.throws(
    () => createTransport({ url: "https://example.test", resolve_ip: "not-an-ip" }),
    /valid IP address/,
  );
});

test("accepts IPv4 and IPv6 DNS overrides", async () => {
  const ipv4 = createTransport({ url: "https://example.test", resolve_ip: "127.0.0.1" });
  const ipv6 = createTransport({ url: "https://example.test", resolve_ip: "::1" });
  await Promise.all([ipv4.close(), ipv6.close()]);
});
