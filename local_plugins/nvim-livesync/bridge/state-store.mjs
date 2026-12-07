import fs from "node:fs/promises";
import path from "node:path";

const EMPTY_STATE = Object.freeze({
  version: 1,
  remote_since: "",
  remote_created: null,
  files: {},
});

export class StateStore {
  constructor(stateDir) {
    this.stateDir = stateDir;
    this.path = path.join(stateDir, "state.json");
    this.state = structuredClone(EMPTY_STATE);
    this.writeChain = Promise.resolve();
  }

  async load() {
    await fs.mkdir(this.stateDir, { recursive: true, mode: 0o700 });
    try {
      const parsed = JSON.parse(await fs.readFile(this.path, "utf8"));
      if (parsed.version !== 1 || typeof parsed.files !== "object") {
        throw new Error("unsupported state format");
      }
      this.state = { ...structuredClone(EMPTY_STATE), ...parsed };
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
    }
    return this.state;
  }

  get(pathname) {
    return this.state.files[pathname];
  }

  set(pathname, value) {
    this.state.files[pathname] = value;
  }

  delete(pathname) {
    delete this.state.files[pathname];
  }

  save() {
    this.writeChain = this.writeChain.catch(() => {}).then(async () => {
      const temporary = `${this.path}.${process.pid}.tmp`;
      await fs.writeFile(temporary, JSON.stringify(this.state, null, 2), { mode: 0o600 });
      await fs.rename(temporary, this.path);
    });
    return this.writeChain;
  }
}
