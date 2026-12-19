/**
 * Pure recipe title cleanup for messy / OCR-imported cookbook titles.
 *
 * Mirrors `RecipeTitleCleaner` in `CookYourBooksDomain` (Swift).
 *
 * Rules:
 * 1. Trims and collapses internal whitespace runs into single spaces.
 * 2. Strips stray trailing `.` and `:` punctuation (when non-empty text remains).
 * 3. Leaves already mixed-case titles alone (other than whitespace/punctuation cleanup).
 * 4. Converts ALL-CAPS or all-lowercase titles to clean English Title Case:
 *    - Lowercases common English/French/Italian small words except at the start,
 *      at the end, or after `:`, `—`, `–`, `-`, `/`, or `(`.
 *    - Handles hyphens and apostrophes cleanly without capitalizing `'s` or contractions.
 */

const SMALL_WORDS = new Set([
  'a',
  'an',
  'and',
  'as',
  'at',
  'by',
  'for',
  'from',
  'in',
  'of',
  'on',
  'or',
  'per',
  'the',
  'to',
  'with',
  'à',
  'au',
  'aux',
  'de',
  'del',
  'della',
  'di',
  'du',
  'e',
  'ed',
  'et',
  'la',
  'le',
]);

const ORDINAL_SUFFIXES = new Set(['st', 'nd', 'rd', 'th']);
const ELISION_PREFIXES = new Set(['d', 'l', 'o']);

const LETTER_RE = /\p{L}/u;
const DIGIT_RE = /\p{Nd}/u;
const TOKEN_SPLIT_RE = /([-–—/:])/;

function isLetter(ch: string): boolean {
  return LETTER_RE.test(ch);
}

function isDigit(ch: string): boolean {
  return DIGIT_RE.test(ch);
}

function isUniformCase(text: string): boolean {
  let hasUpper = false;
  let hasLower = false;
  for (const ch of text) {
    if (!isLetter(ch)) continue;
    const lower = ch.toLowerCase();
    const upper = ch.toUpperCase();
    if (lower === upper) continue; // caseless script
    if (ch !== lower) hasUpper = true;
    if (ch !== upper) hasLower = true;
    if (hasUpper && hasLower) return false;
  }
  return hasUpper !== hasLower;
}

function capitalizeFirstChar(word: string): string {
  const chars = Array.from(word);
  if (chars.length === 0) return word;
  chars[0] = chars[0]!.toUpperCase();
  return chars.join('');
}

function formatCoreWord(core: string, forceCapitalize: boolean, precededByDigit: boolean): string {
  const lower = core.toLowerCase();
  if (precededByDigit && ORDINAL_SUFFIXES.has(lower)) {
    return lower;
  }
  if (!forceCapitalize && SMALL_WORDS.has(lower)) {
    return lower;
  }

  // Handle French/Italian/Irish elisions like l'Orange, d'Olive, O'Brien
  // without ever capitalizing English possessives/contractions ('s, 't, 're, 'll, 've, 'd, 'm).
  const chars = Array.from(lower);
  if (chars.length >= 5) {
    const first = chars[0]!;
    const second = chars[1]!;
    if (
      ELISION_PREFIXES.has(first) &&
      (second === "'" || second === '’') &&
      isLetter(chars[2]!) &&
      chars.slice(2).every((c) => isLetter(c))
    ) {
      chars[0] = first.toUpperCase();
      chars[2] = chars[2]!.toUpperCase();
      return chars.join('');
    }
  }

  return capitalizeFirstChar(lower);
}

function titleCasePart(part: string, forceCapitalize: boolean): string {
  const chars = Array.from(part);
  let firstLetter = -1;
  let lastLetter = -1;
  for (let i = 0; i < chars.length; i += 1) {
    if (isLetter(chars[i]!)) {
      if (firstLetter === -1) firstLetter = i;
      lastLetter = i;
    }
  }
  if (firstLetter === -1) return part;

  const leading = chars.slice(0, firstLetter).join('');
  const core = chars.slice(firstLetter, lastLetter + 1).join('');
  const trailing = chars.slice(lastLetter + 1).join('');

  const opensGroup = leading.includes('(') || leading.includes('[');
  const precededByDigit = firstLetter > 0 && isDigit(chars[firstLetter - 1]!);
  const formattedCore = formatCoreWord(core, forceCapitalize || opensGroup, precededByDigit);
  return leading + formattedCore + trailing;
}

function titleCaseToken(token: string, forceCapitalize: boolean): string {
  const segments = token.split(TOKEN_SPLIT_RE);
  return segments
    .map((segment, index) => {
      // Odd indices are captured delimiters from TOKEN_SPLIT_RE.
      if (index % 2 === 1) return segment;
      return titleCasePart(segment, index === 0 ? forceCapitalize : true);
    })
    .join('');
}

function endsWithMajorPunctuation(token: string): boolean {
  return (
    token.endsWith(':') ||
    token.endsWith('—') ||
    token.endsWith('–') ||
    token.endsWith('-') ||
    token.endsWith('/')
  );
}

function titleCaseWords(text: string): string {
  const tokens = text.split(' ');
  let afterMajor = false;
  const result: string[] = [];

  for (let i = 0; i < tokens.length; i += 1) {
    const token = tokens[i]!;
    const isFirst = i === 0;
    const isLast = i === tokens.length - 1;
    const forceCapitalize = isFirst || isLast || afterMajor;
    result.push(titleCaseToken(token, forceCapitalize));
    afterMajor = endsWithMajorPunctuation(token);
  }

  return result.join(' ');
}

export function cleanRecipeTitle(raw: string): string {
  const collapsed = raw.trim().replace(/\s+/g, ' ');
  if (collapsed.length === 0) return '';

  const stripped = collapsed.replace(/[\s.:]+$/, '');
  const normalized = stripped.length > 0 ? stripped : collapsed;

  if (isUniformCase(normalized)) {
    return titleCaseWords(normalized);
  }

  // Handle "ALL-CAPS TITLE (Mixed-case subtitle)" common in translated/bilingual cookbooks.
  const parenMatch = normalized.match(/^([^()]+?)(\s*\([^()]+\))$/);
  if (parenMatch) {
    const head = parenMatch[1]!.trim();
    if (isUniformCase(head)) {
      return `${titleCaseWords(head)}${parenMatch[2]!}`;
    }
  }

  return normalized;
}

export interface RecipeTitleCleanupProposal {
  readonly id: string;
  readonly currentTitle: string;
  readonly suggestedTitle: string;
}

/**
 * Returns only recipes whose cleaned title differs from their current title
 * and produces a non-empty replacement.
 */
export function findRecipeTitleCleanups<T extends { readonly id: string; readonly title: string }>(
  recipes: readonly T[],
): RecipeTitleCleanupProposal[] {
  const proposals: RecipeTitleCleanupProposal[] = [];
  for (const recipe of recipes) {
    const suggested = cleanRecipeTitle(recipe.title);
    if (suggested.length > 0 && suggested !== recipe.title) {
      proposals.push({
        id: recipe.id,
        currentTitle: recipe.title,
        suggestedTitle: suggested,
      });
    }
  }
  return proposals;
}
