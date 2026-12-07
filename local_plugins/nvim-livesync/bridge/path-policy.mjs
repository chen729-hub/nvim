import path from "node:path";

import { minimatch } from "minimatch";

export function normaliseRelativePath(input) {
  if (typeof input !== "string" || input.includes("\0")) {
    throw new Error("invalid path");
  }
  const slashed = input.replaceAll("\\", "/").replace(/^\.\//, "");
  const segments = slashed.split("/");
  if (
    slashed === ""
    || path.posix.isAbsolute(slashed)
    || path.win32.isAbsolute(input)
    // Colons also identify LiveSync internal records and Windows alternate streams.
    || slashed.includes(":")
    || segments.some((segment) => segment === "" || segment === "." || segment === "..")
    || (process.platform === "win32" && segments.some((segment) =>
      /[<>"|?*\x00-\x1f]/.test(segment)
      || /[. ]$/.test(segment)
      || /^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(segment)))
  ) {
    throw new Error(`path is not relative: ${input}`);
  }
  const normal = path.posix.normalize(slashed);
  if (normal === ".." || normal.startsWith("../") || normal.includes("/../")) {
    throw new Error(`path escapes the vault: ${input}`);
  }
  return normal;
}

export function createPathPolicy(sync = {}) {
  const include = Array.isArray(sync.include) && sync.include.length ? sync.include : ["**"];
  const exclude = Array.isArray(sync.exclude) ? sync.exclude : [];
  const options = { dot: true, nocase: process.platform === "win32" };
  // DirectFileManipulator keeps syncInternalFiles=false: its entry manager
  // rejects every root dotfile/directory before writing. Filter them here too,
  // including scans, explicit commands and watches, so startup cannot abort.
  const isExcluded = (relative) => relative.startsWith(".") || exclude.some((pattern) => {
    const base = pattern.endsWith("/**") ? pattern.slice(0, -3) : pattern;
    return minimatch(relative, pattern, options)
      || minimatch(relative, base, options)
      || relative.startsWith(`${base.replace(/\/$/, "")}/`);
  });
  return {
    excludes(input) {
      let relative;
      try {
        relative = normaliseRelativePath(input);
      } catch {
        return true;
      }
      return isExcluded(relative);
    },
    accepts(input) {
      let relative;
      try {
        relative = normaliseRelativePath(input);
      } catch {
        return false;
      }
      const included = include.some((pattern) => minimatch(relative, pattern, options));
      return included && !isExcluded(relative);
    },
  };
}
