import { DirectFileManipulator } from "@vrtmrz/livesync-commonlib";

// LiveSync may retain deletion metadata after garbage-collecting its chunks.
// This override is also used by the official client's change-feed callbacks.
export class SafeFileManipulator extends DirectFileManipulator {
  async getByMeta(meta) {
    if (meta.deleted || meta._deleted) {
      return { ...meta, data: [] };
    }
    try {
      return await super.getByMeta(meta);
    } catch (error) {
      // An unreadable live document is NOT a deletion or an empty document.
      return {
        ...meta,
        data: [],
        unavailable: true,
        read_error: error.message || "could not load remote document",
      };
    }
  }
}
