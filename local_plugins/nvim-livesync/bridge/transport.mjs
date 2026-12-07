import dns from "node:dns";
import net from "node:net";

import { Agent, fetch as undiciFetch } from "undici";

export function createTransport(connection) {
  const resolveIp = connection.resolve_ip?.trim();
  if (!resolveIp) {
    return {
      fetch: noStoreFetch(globalThis.fetch),
      close: async () => {},
    };
  }

  const addressFamily = net.isIP(resolveIp);
  if (addressFamily === 0) {
    throw new Error(`connection.resolve_ip is not a valid IP address: ${resolveIp}`);
  }

  const targetHost = new URL(connection.url || "https://invalid.local").hostname;
  const fallbackLookup = dns.lookup;
  const dispatcher = new Agent({
    connect: {
      lookup(hostname, options, callback) {
        if (hostname === targetHost) {
          if (options?.all) {
            callback(null, [{ address: resolveIp, family: addressFamily }]);
          } else {
            callback(null, resolveIp, addressFamily);
          }
          return;
        }
        fallbackLookup(hostname, options, callback);
      },
    },
  });
  const request = (input, init = {}) => undiciFetch(input, { ...init, dispatcher });
  return {
    fetch: noStoreFetch(request),
    // A LiveSync changes feed is intentionally long-lived, so graceful
    // Agent.close() can wait forever during plugin shutdown.
    close: async () => await dispatcher.destroy(),
  };
}

function noStoreFetch(fetchImpl) {
  return async (input, init = {}) => {
    const headers = new Headers(init.headers || (input instanceof Request ? input.headers : undefined));
    if (!headers.has("Cache-Control")) headers.set("Cache-Control", "no-cache, no-store");
    return await fetchImpl(input, { ...init, cache: "no-store", headers });
  };
}
