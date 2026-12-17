/**
 * Durable, sidecar-owned metadata for engine sessions:  which Project a thread
 * belongs to, and whether it is archived.
 *
 * The engine knows nothing about either concept, so this is Clutch's own record
 * and it lives beside the sidecar's other state in `$CLUTCH_HOME`.  It is
 * keyed by the engine session id, so archiving a thread never moves or renames
 * anything the engine owns and unarchiving restores it exactly.
 *
 * Writes go through a temp file and a rename so a crash mid-write leaves the
 * previous good copy rather than a truncated one.
 */

import { existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { ENGINE_ORDER } from "../shared/engine-types.ts";

export interface ClutchProject {
  id: string;
  name: string;
  createdAt: string;
}

export interface SessionMetaEntry {
  /** Optional Clutch display title; the engine's original thread is untouched. */
  title?: string;
  /** Project this session belongs to, or absent when unassigned. */
  projectId?: string;
  /** True when the user archived it.  Archiving is reversible. */
  archived?: boolean;
  archivedAt?: string;
  /**
   * The coding tool that owns this thread.
   *
   * Absent on rows written before a project could name its tool.  Those rows
   * stay readable.  A row that names a tool is stored under that tool, so two
   * tools that number a session the same do not share one assignment.
   */
  engine?: string;
}

/** Separates a tool id from a session id in a storage key.  It cannot appear in either. */
export const SESSION_META_KEY_SEPARATOR = "\u0000";

/** One thread a project holds, across every coding tool. */
export interface ProjectMember {
  sessionId: string;
  /** Null when the assignment was saved before the tool was recorded. */
  engine: string | null;
  title?: string;
  archived?: boolean;
}

export interface SessionMetaFile {
  version: 1;
  projects: ClutchProject[];
  sessions: Record<string, SessionMetaEntry>;
}

const EMPTY: SessionMetaFile = { version: 1, projects: [], sessions: {} };

export function sessionMetaPath(clutchHome: string): string {
  return join(clutchHome, "session-meta.json");
}

/** Parse defensively:  a hand-edited or truncated file must not take the
 *  sidecar down, so anything unusable falls back to an empty record. */
export function parseSessionMeta(raw: string): SessionMetaFile {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return { ...EMPTY, projects: [], sessions: {} };
  }
  if (typeof parsed !== "object" || parsed === null) return { ...EMPTY, projects: [], sessions: {} };
  const obj = parsed as Record<string, unknown>;

  const projects: ClutchProject[] = [];
  if (Array.isArray(obj.projects)) {
    for (const entry of obj.projects) {
      if (typeof entry !== "object" || entry === null) continue;
      const p = entry as Record<string, unknown>;
      if (typeof p.id !== "string" || !p.id) continue;
      if (typeof p.name !== "string") continue;
      projects.push({
        id: p.id,
        name: p.name,
        createdAt: typeof p.createdAt === "string" ? p.createdAt : new Date(0).toISOString(),
      });
    }
  }

  const sessions: Record<string, SessionMetaEntry> = {};
  if (typeof obj.sessions === "object" && obj.sessions !== null) {
    for (const [id, value] of Object.entries(obj.sessions as Record<string, unknown>)) {
      if (typeof value !== "object" || value === null) continue;
      const entry: SessionMetaEntry = {};
      const s = value as Record<string, unknown>;
      const title = normalizeSessionTitle(s.title);
      if (title) entry.title = title;
      if (typeof s.projectId === "string" && s.projectId) entry.projectId = s.projectId;
      if (s.archived === true) entry.archived = true;
      if (typeof s.archivedAt === "string") entry.archivedAt = s.archivedAt;
      const engine = storedEngine(s.engine);
      if (engine) entry.engine = engine;
      // Drop entries that carry no meaning so the file does not accumulate
      // empty objects for every session ever opened.
      if (Object.keys(entry).length > 0) sessions[id] = entry;
    }
  }

  return { version: 1, projects, sessions };
}

export function loadSessionMeta(file: string): SessionMetaFile {
  try {
    return parseSessionMeta(readFileSync(file, "utf8"));
  } catch {
    return { ...EMPTY, projects: [], sessions: {} };
  }
}

export function saveSessionMeta(file: string, data: SessionMetaFile): void {
  mkdirSync(dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${randomBytes(6).toString("hex")}`;
  writeFileSync(tmp, `${JSON.stringify({ ...data, version: 1 }, null, 2)}\n`, { mode: 0o600 });
  try {
    renameSync(tmp, file);
  } catch {
    try {
      unlinkSync(tmp);
    } catch {
      /* tmp may already be gone */
    }
    throw new Error("session metadata could not be saved");
  }
}

export function newProjectId(): string {
  return `prj_${randomBytes(8).toString("hex")}`;
}

/** Project names are user-facing, so trim, collapse runs of whitespace, and
 *  cap the length rather than storing whatever arrived. */
export function normalizeProjectName(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const name = raw.replace(/\s+/g, " ").trim();
  if (!name) return null;
  return name.slice(0, 80);
}

export function normalizeSessionTitle(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  return raw.replace(/\s+/g, " ").trim().slice(0, 120) || null;
}

/** A tool id safe to store.  Anything else is dropped rather than keyed. */
export function storedEngine(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const engine = raw.trim();
  if (!engine || engine.length > 40 || engine.includes(SESSION_META_KEY_SEPARATOR)) return undefined;
  return engine;
}

/** Storage key for a thread once its coding tool is known. */
export function scopedSessionMetaKey(engine: string, sessionId: string): string {
  return `${engine}${SESSION_META_KEY_SEPARATOR}${sessionId}`;
}

/** Split a storage key.  A legacy key has no tool. */
export function splitSessionMetaKey(key: string): { engine: string | null; sessionId: string } {
  const index = key.indexOf(SESSION_META_KEY_SEPARATOR);
  if (index <= 0 || index >= key.length - 1) return { engine: null, sessionId: key };
  return { engine: key.slice(0, index), sessionId: key.slice(index + 1) };
}

/**
 * The row for one thread on one tool.
 *
 * A tool-scoped row wins.  A legacy row, keyed by session id alone, still
 * applies when it names no other tool.  Two tools therefore keep separate
 * assignments even when they number a session the same.
 */
export function lookupSessionMeta(
  data: SessionMetaFile,
  sessionId: string,
  engine?: string | null,
): SessionMetaEntry | undefined {
  if (engine) {
    const scoped = data.sessions[scopedSessionMetaKey(engine, sessionId)];
    if (scoped) return scoped;
  }
  const bare = data.sessions[sessionId];
  if (!bare || splitSessionMetaKey(sessionId).engine) return bare;
  if (engine && bare.engine && bare.engine !== engine) return undefined;
  return bare;
}

/** Every thread assigned to a project, one row per tool and session. */
export function projectMembers(data: SessionMetaFile, projectId: string): ProjectMember[] {
  const byIdentity = new Map<string, ProjectMember>();
  for (const [key, entry] of Object.entries(data.sessions)) {
    if (entry.projectId !== projectId) continue;
    const parsed = splitSessionMetaKey(key);
    const engine = parsed.engine ?? entry.engine ?? null;
    const sessionId = parsed.sessionId;
    const identity = `${engine ?? ""}${SESSION_META_KEY_SEPARATOR}${sessionId}`;
    const member: ProjectMember = {
      sessionId,
      engine,
      ...(entry.title ? { title: entry.title } : {}),
      ...(entry.archived ? { archived: true } : {}),
    };
    const existing = byIdentity.get(identity);
    if (!existing || parsed.engine) byIdentity.set(identity, member);
  }
  const rank = (engine: string | null) => {
    if (!engine) return ENGINE_ORDER.length + 1;
    const index = ENGINE_ORDER.indexOf(engine as (typeof ENGINE_ORDER)[number]);
    return index === -1 ? ENGINE_ORDER.length : index;
  };
  return [...byIdentity.values()].sort((left, right) => {
    const byEngine = rank(left.engine) - rank(right.engine);
    if (byEngine !== 0) return byEngine;
    const byTitle = (left.title ?? "").localeCompare(right.title ?? "");
    if (byTitle !== 0) return byTitle;
    return left.sessionId.localeCompare(right.sessionId);
  });
}

function entryHasMeaning(entry: SessionMetaEntry): boolean {
  return Boolean(entry.title || entry.projectId || entry.archived);
}

export function upsertSession(
  data: SessionMetaFile,
  sessionId: string,
  patch: { projectId?: string | null; archived?: boolean; title?: string | null; engine?: string | null },
): SessionMetaEntry {
  const engine = storedEngine(patch.engine);
  const key = engine ? scopedSessionMetaKey(engine, sessionId) : sessionId;
  const bare = data.sessions[sessionId];
  const bareIsLegacy = Boolean(bare) && splitSessionMetaKey(sessionId).engine === null;
  const bareUsable = bareIsLegacy && (!engine || !bare?.engine || bare.engine === engine);
  const current = data.sessions[key] ?? (engine && bareUsable ? { ...bare } : engine ? {} : { ...(bare ?? {}) });
  const next: SessionMetaEntry = { ...current };
  if (patch.title !== undefined) {
    const title = normalizeSessionTitle(patch.title);
    if (title) next.title = title;
    else delete next.title;
  }
  if (patch.projectId !== undefined) {
    if (patch.projectId) next.projectId = patch.projectId;
    else delete next.projectId;
  }
  if (patch.archived !== undefined) {
    if (patch.archived) {
      next.archived = true;
      next.archivedAt = new Date().toISOString();
    } else {
      delete next.archived;
      delete next.archivedAt;
    }
  }
  if (engine) next.engine = engine;
  else if (patch.engine === null) delete next.engine;
  if (entryHasMeaning(next)) data.sessions[key] = next;
  else delete data.sessions[key];
  // The first write that names a tool owns the older unscoped row.  An
  // unscoped row cannot honestly belong to two tools, so it moves rather
  // than being copied onto both.
  if (engine && bareUsable && key !== sessionId) delete data.sessions[sessionId];
  return next;
}

export function removeProject(data: SessionMetaFile, projectId: string): boolean {
  const before = data.projects.length;
  data.projects = data.projects.filter((p) => p.id !== projectId);
  if (data.projects.length === before) return false;
  // A deleted project must not leave assignments pointing at nothing.
  for (const [id, entry] of Object.entries(data.sessions)) {
    if (entry.projectId === projectId) {
      const next = { ...entry };
      delete next.projectId;
      if (entryHasMeaning(next)) data.sessions[id] = next;
      else delete data.sessions[id];
    }
  }
  return true;
}

export function defaultSessionMetaFile(clutchHome = process.env.CLUTCH_HOME ?? join(homedir(), ".clutch")): string {
  return sessionMetaPath(clutchHome);
}

export function sessionMetaExists(file: string): boolean {
  return existsSync(file);
}
