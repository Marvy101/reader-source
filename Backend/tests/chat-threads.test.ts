import { expect, it } from "vitest";
import { syncMarksSchema, threadWriteSchema } from "../src/validation.js";

const message = { id: "a2bb6832-c2bb-4045-b33d-92c6a12bd543", role: { reader: {} }, text: "hello" };
const input = { revision: 0, updated: 1, snapshot: { messages: [message], draftQuestion: "" } };

it("accepts Apple chat snapshots and preserves passage metadata", () => {
  const snapshot = { ...input.snapshot, source: { publicationTitle: "Book" } };
  expect(threadWriteSchema.parse({ ...input, snapshot }).snapshot).toEqual(snapshot);
});
it("rejects client ownership, invalid versions, drafts and oversized chats", () => {
  for (const change of [
    { user_id: "another" }, { revision: -1 },
    { snapshot: { ...input.snapshot, draftQuestion: "unsent" } },
    { snapshot: { ...input.snapshot, messages: [{ ...message, text: "a".repeat(3800000) }] } },
  ]) expect(threadWriteSchema.safeParse({ ...input, ...change }).success).toBe(false);
});

it("allows an empty annotation pull and rejects invalid marks and client ownership", () => {
  const mark = {
    id: message.id, locator: { position: 1 }, publicationFingerprint: "sample",
    selectedText: "example", highlightColor: "lemon", createdAt: 1, updatedAt: 2,
  };
  expect(syncMarksSchema.parse({ annotations: [] }).annotations).toEqual([]);
  expect(syncMarksSchema.parse({ annotations: [mark] }).annotations).toEqual([mark]);
  expect(syncMarksSchema.safeParse({ user_id: "other", annotations: [mark] }).success).toBe(false);
  expect(syncMarksSchema.safeParse({ annotations: [{ ...mark, highlightColor: "invalid" }] }).success).toBe(false);
});
