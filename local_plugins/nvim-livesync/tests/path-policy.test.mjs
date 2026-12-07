import assert from "node:assert/strict";
import test from "node:test";

import { createPathPolicy, normaliseRelativePath } from "../bridge/path-policy.mjs";

test("normaliseRelativePath accepts vault-relative paths", () => {
  assert.equal(normaliseRelativePath("notes\\today.md"), "notes/today.md");
  assert.equal(normaliseRelativePath("./notes/today.md"), "notes/today.md");
});

test("normaliseRelativePath rejects traversal and absolute paths", () => {
  for (const candidate of [
    "../secret",
    "notes/../../secret",
    "notes/../secret",
    "notes/./secret",
    "/etc/passwd",
    "C:\\secret",
    "",
  ]) {
    assert.throws(() => normaliseRelativePath(candidate));
  }
});

test("path policy includes notes and excludes private/plugin paths", () => {
  const policy = createPathPolicy({
    include: ["**/*.md", "README"],
    exclude: [".obsidian/**", "private/**"],
  });

  assert.equal(policy.accepts("notes/a.md"), true);
  assert.equal(policy.accepts("README"), true);
  assert.equal(policy.accepts("image.png"), false);
  assert.equal(policy.accepts("private/a.md"), false);
  assert.equal(policy.excludes(".obsidian/plugins/x/data.json"), true);
});

test("path policy rejects internal prefixes and Windows alternate streams", () => {
  const policy = createPathPolicy();
  for (const candidate of ["i:settings.json", "notes/file.md:secret", "notes/C:relative.md"]) {
    assert.throws(() => normaliseRelativePath(candidate));
    assert.equal(policy.accepts(candidate), false);
  }
});

test("path policy skips root dotfiles rejected by the direct LiveSync client", () => {
  const policy = createPathPolicy({ include: ["**"], exclude: [] });
  for (const candidate of [".env.obf", "./.env.obf", ".hidden", ".hidden/note.md"]) {
    assert.equal(policy.accepts(candidate), false, candidate);
    assert.equal(policy.excludes(candidate), true, candidate);
  }
  // Match the library's root-prefix rule, not every dot in a filename.
  assert.equal(policy.accepts("notes/.hidden.md"), true);
  assert.equal(policy.accepts("notes/example.obf"), true);
});

test("Windows device names and aliased paths cannot target local files", {
  skip: process.platform !== "win32",
}, () => {
  const policy = createPathPolicy();
  for (const candidate of ["NUL", "notes/CON.md", "COM1.txt", "notes/a.md.", "notes/a.md ", "notes/a?.md"]) {
    assert.equal(policy.accepts(candidate), false);
  }
  assert.equal(policy.accepts("notes/CONCEPT.md"), true);
});
