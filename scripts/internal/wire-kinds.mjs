#!/usr/bin/env node

// Single source of truth for the roster-mutation "kind" values this client
// version accepts on the wire. Every acceptance check across the sync,
// roster, and storage layers imports from here, so a new kind is added in
// exactly one place instead of the several call sites that used to carry
// their own copy of the same literal list.
export const MEMBER_JOINED_KIND = "member_joined";

export const ROSTER_KINDS = Object.freeze([
  MEMBER_JOINED_KIND, "member_left", "member_renamed", "key_rotated",
]);

// key_rotated is always routed through the roster driver and key activation
// before it would reach one of the filters that separate a storage-applied
// roster mutation from a plain message, so those filters use this subset.
export const STORAGE_ROSTER_KINDS = Object.freeze(
  ROSTER_KINDS.filter((kind) => kind !== "key_rotated"),
);
