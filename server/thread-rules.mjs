export const isChildThread = (thread) => Boolean(thread?.parentThreadId) && Boolean(thread.source?.startsWith('bot:'));

// Cards count in every thread that is not a child, not ephemeral and not archived.
export const countsCards = (thread) => Boolean(thread) && !isChildThread(thread) && !thread.ephemeral && !thread.archived;

// The same rule as SQL, for a query over `threads` aliased as `t`. Keep it in step with countsCards (a test checks they agree).
export const SQL_NOT_CHILD = `NOT (t.parentThreadId IS NOT NULL AND t.source LIKE 'bot:%')`;
export const SQL_COUNTS_CARDS = `t.archived = 0 AND t.ephemeral = 0 AND ${SQL_NOT_CHILD}`;

// A routine thread (server 1.30.0) is In Routines while it has a routine and was not promoted: it shows only under Routines.
// Promotion (store.promoteThread) moves it into its bot's list; a thread without a routine is never In Routines.
export const isInRoutines = (thread) => Boolean(thread?.routine) && !thread.promoted;
export const SQL_NOT_IN_ROUTINES = `NOT (t.routine IS NOT NULL AND t.promoted = 0)`;

export const NEEDS_OWNER_WORDS = ['NEEDS_OWNER', 'NEEDS_STEVE'];
export const NEEDS_OWNER_PATTERN = /\b(?:NEEDS_OWNER|NEEDS_STEVE)\b/;
export const isNeedsOwnerLine = (line) => NEEDS_OWNER_WORDS.includes(String(line).trim().replace(/^\*\*|\*\*$/g, ''));

/** The v1 wire value for a message or thread that started with the owner typing in an app. Stored rows and installed apps use it. */
export const OWNER_SOURCE = 'steve';
