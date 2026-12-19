import { type ConversionRegistry, createRegistry } from '../conversion/registry.js';
import { type Ingredient, isMeasured, measured } from '../model/ingredient.js';
import type { Instruction, SimplifiedStep, Temperature } from '../model/instruction.js';
import type { MulticookPhase, MulticookRecipeEntry, MulticookSession } from '../model/multicook.js';
import {
  exact,
  formatQuantity,
  getUnit,
  type Quantity,
  quantityToNumber,
  scaleQuantity,
} from '../model/quantity.js';
import type { Recipe } from '../model/recipe.js';
import {
  canonicalUnitName,
  findUnit,
  unitByName,
  type UnitDimension,
  type UnitSystem,
} from '../model/unit.js';
import { extractIngredientTerms } from './ingredientTerms.js';

export interface DetectedStepDuration {
  readonly label: string;
  readonly seconds: number;
}

export interface OverlayIngredientContribution {
  readonly recipeId: string;
  readonly recipeTitle: string;
  readonly colorIndex: number;
  readonly ingredientId: string;
  readonly originalName: string;
  readonly quantityText: string;
  readonly preparation?: string;
  readonly notes?: string;
}

export interface OverlayIngredientGroup {
  readonly key: string;
  readonly displayName: string;
  readonly combinedQuantityText: string;
  readonly isShared: boolean;
  readonly recipeIds: readonly string[];
  readonly contributions: readonly OverlayIngredientContribution[];
  readonly batchPrepHint?: string;
}

export type EquipmentCategory = 'BOWL' | 'COOKWARE' | 'BAKEWARE' | 'APPLIANCE' | 'TOOL';

export interface EquipmentSizeBreakdown {
  readonly size: string;
  readonly count: number;
  readonly recipeIds: readonly string[];
}

export interface EquipmentRollupItem {
  readonly key: string;
  readonly name: string;
  readonly category: EquipmentCategory;
  readonly recommendedCount: number;
  readonly sizeBreakdown: readonly EquipmentSizeBreakdown[];
  readonly recipeIds: readonly string[];
  readonly isShared: boolean;
  readonly notes?: string;
}

export type ResourceConflictKind = 'OVEN_MATCH' | 'OVEN_TEMP_CONFLICT' | 'SHARED_APPLIANCE';

export interface ResourceConflict {
  readonly id: string;
  readonly kind: ResourceConflictKind;
  readonly severity: 'INFO' | 'WARNING';
  readonly title: string;
  readonly detail: string;
  readonly recipeIds: readonly string[];
  readonly temperaturesF?: readonly number[];
}

export interface OverlayStepIngredientRef {
  readonly ingredientId: string;
  readonly name: string;
  readonly quantityText?: string;
  readonly sharedKey: string;
  readonly isShared: boolean;
  readonly otherRecipeTitles: readonly string[];
}

export interface OverlayStep {
  readonly id: string;
  readonly recipeId: string;
  readonly recipeTitle: string;
  readonly colorIndex: number;
  readonly stepNumber: number;
  readonly totalStepsInRecipe: number;
  readonly phase: MulticookPhase;
  readonly text: string;
  readonly simplifiedSteps?: readonly SimplifiedStep[];
  readonly subInstructions?: readonly string[];
  readonly notes?: string;
  readonly temperature?: Temperature;
  readonly durations: readonly DetectedStepDuration[];
  readonly estimatedDurationSec: number;
  readonly ingredientRefs: readonly OverlayStepIngredientRef[];
  readonly suggestedStartMinutes: number;
}

export interface LinkedSubRecipeSuggestion {
  readonly sourceRecipeId: string;
  readonly sourceRecipeTitle: string;
  readonly ingredientName: string;
  readonly linkedRecipeId: string;
}

export interface PreparedMulticookRecipe {
  readonly entry: MulticookRecipeEntry;
  readonly recipe: Recipe;
}

export interface MulticookOverlayResult {
  readonly preparedRecipes: readonly PreparedMulticookRecipe[];
  readonly ingredients: readonly OverlayIngredientGroup[];
  readonly sharedIngredientCount: number;
  readonly equipment: readonly EquipmentRollupItem[];
  readonly totalBowlCount: number;
  readonly conflicts: readonly ResourceConflict[];
  readonly timeline: readonly OverlayStep[];
  readonly totalEstimatedMinutes: number;
  readonly linkedSuggestions: readonly LinkedSubRecipeSuggestion[];
  readonly fingerprint: string;
}

// ============================================================
// 1. Duration & Temperature Parsing
// ============================================================

export const MAX_COOK_DURATION_SECONDS = 72 * 3600;

const DURATION_RE =
  /\b(\d+(?:\.\d+)?)\s*(?:(?:-|–|—|\bto\b)\s*(\d+(?:\.\d+)?)\s*)?(hours?|hrs?|hr|h|minutes?|mins?|min|seconds?|secs?|sec)\b/gi;

export function formatDurationClock(seconds: number): string {
  const s = Math.max(0, Math.round(seconds));
  const hrs = Math.floor(s / 3600);
  const mins = Math.floor((s % 3600) / 60);
  const rem = s % 60;
  if (hrs > 0) {
    return mins > 0 ? `${hrs}h ${mins}m` : `${hrs}h`;
  }
  if (mins > 0) {
    return rem > 0 ? `${mins}m ${rem}s` : `${mins}m`;
  }
  return `${rem}s`;
}

export function parseStepDurations(text: string): DetectedStepDuration[] {
  const out: DetectedStepDuration[] = [];
  const seen = new Set<number>();
  DURATION_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = DURATION_RE.exec(text)) !== null) {
    const rawFirst = match[1];
    const rawUnit = match[3];
    if (!rawFirst || !rawUnit) continue;
    const first = Number(rawFirst);
    const second = match[2] ? Number(match[2]) : first;
    const unitRaw = rawUnit.toLowerCase();
    if (!Number.isFinite(first) || !Number.isFinite(second)) continue;
    // Use the upper bound of a range ("20 to 25 minutes" -> 25 min) for planning.
    const val = Math.max(first, second);
    let mult = 60;
    if (unitRaw.startsWith('h')) mult = 3600;
    else if (unitRaw.startsWith('s')) mult = 1;
    const secs = Math.round(val * mult);
    if (secs <= 0 || secs > MAX_COOK_DURATION_SECONDS) continue;
    if (seen.has(secs)) continue;
    seen.add(secs);
    out.push({ label: formatDurationClock(secs), seconds: secs });
  }
  return out;
}

export function durationsForInstruction(step: Instruction): DetectedStepDuration[] {
  const out: DetectedStepDuration[] = [];
  const seen = new Set<number>();
  for (const ss of step.simplifiedSteps ?? []) {
    if (ss.durationSec && ss.durationSec > 0 && ss.durationSec <= MAX_COOK_DURATION_SECONDS) {
      if (!seen.has(ss.durationSec)) {
        seen.add(ss.durationSec);
        out.push({ label: formatDurationClock(ss.durationSec), seconds: ss.durationSec });
      }
    }
  }
  if (out.length > 0) return out;
  return parseStepDurations(step.text);
}

const TEMP_RE = /\b(\d{3})\s*°?\s*(F|C|degrees?\s*[FC]|fahrenheit|celsius)\b/i;

export function extractStepTemperature(step: Instruction): Temperature | undefined {
  if (step.temperature) return step.temperature;
  for (const ss of step.simplifiedSteps ?? []) {
    if (ss.temperature) return ss.temperature;
  }
  const m = step.text.match(TEMP_RE);
  if (!m?.[1] || !m[2]) return undefined;
  const val = Number(m[1]);
  if (!Number.isFinite(val)) return undefined;
  const unitToken = m[2].toUpperCase();
  const unit = unitToken.includes('C') ? 'CELSIUS' : 'FAHRENHEIT';
  return { value: val, unit };
}

function toFahrenheit(temp: Temperature): number {
  return temp.unit === 'CELSIUS' ? Math.round((temp.value * 9) / 5 + 32) : Math.round(temp.value);
}

// ============================================================
// 2. Smart Ingredient Overlay
// ============================================================

const INGREDIENT_SYNONYM_MAP: Readonly<Record<string, string>> = {
  'granulated sugar': 'sugar',
  'white sugar': 'sugar',
  'caster sugar': 'sugar',
  'superfine sugar': 'sugar',
  'kosher salt': 'salt',
  'sea salt': 'salt',
  'table salt': 'salt',
  'fine sea salt': 'salt',
  'extra virgin olive oil': 'olive oil',
  'virgin olive oil': 'olive oil',
  'black pepper': 'pepper',
  'ground black pepper': 'pepper',
  'cracked black pepper': 'pepper',
  'all purpose flour': 'all-purpose flour',
  'ap flour': 'all-purpose flour',
};

export function canonicalIngredientKey(rawName: string): string {
  const extracted = extractIngredientTerms(rawName);
  const base = (extracted.normalized || rawName.toLowerCase().trim()).replace(/\s+/g, ' ').trim();
  const mapped = INGREDIENT_SYNONYM_MAP[base];
  if (mapped) return mapped;
  // Light singularization for common plural staples ("eggs" -> "egg", "onions" -> "onion", "cloves" stripped)
  if (base.endsWith('oes') && base.length > 4) return base.slice(0, -2);
  if (base.endsWith('s') && !base.endsWith('ss') && !base.endsWith('us') && base.length > 3) {
    return base.slice(0, -1);
  }
  return base;
}

function titleCaseFirst(s: string): string {
  if (!s) return s;
  return s.charAt(0).toUpperCase() + s.slice(1);
}

interface MeasuredBucket {
  unit: string;
  dimension: UnitDimension | 'UNKNOWN';
  amount: number;
}

function preferredDisplayUnit(
  dim: UnitDimension,
  totalInBase: number,
  baseUnit: string,
): { amount: number; unit: string } {
  if (dim === 'VOLUME') {
    if (baseUnit === 'teaspoon') {
      if (totalInBase >= 48) return { amount: totalInBase / 48, unit: 'cup' };
      if (totalInBase >= 3) return { amount: totalInBase / 3, unit: 'tablespoon' };
      return { amount: totalInBase, unit: 'teaspoon' };
    }
    if (baseUnit === 'milliliter') {
      if (totalInBase >= 1000) return { amount: totalInBase / 1000, unit: 'liter' };
      return { amount: totalInBase, unit: 'milliliter' };
    }
  }
  if (dim === 'WEIGHT') {
    if (baseUnit === 'gram') {
      if (totalInBase >= 1000) return { amount: totalInBase / 1000, unit: 'kilogram' };
      return { amount: totalInBase, unit: 'gram' };
    }
    if (baseUnit === 'ounce') {
      if (totalInBase >= 16) return { amount: totalInBase / 16, unit: 'pound' };
      return { amount: totalInBase, unit: 'ounce' };
    }
  }
  return { amount: totalInBase, unit: baseUnit };
}

function combineQuantities(
  quantities: readonly Quantity[],
  ingredientName: string,
  registry: ConversionRegistry,
): string {
  if (quantities.length === 0) return 'as needed';
  const single = quantities[0];
  if (quantities.length === 1 && single) return formatQuantity(single);

  const buckets: MeasuredBucket[] = [];

  for (const q of quantities) {
    const rawUnit = getUnit(q);
    const canon = canonicalUnitName(rawUnit);
    const def = unitByName(canon) ?? findUnit(canon);
    const dim: UnitDimension | 'UNKNOWN' = def?.dimension ?? 'UNKNOWN';
    const val = quantityToNumber(q);

    // Try merging into an existing bucket
    let merged = false;
    for (const b of buckets) {
      if (b.unit === canon) {
        b.amount += val;
        merged = true;
        break;
      }
      if (dim !== 'UNKNOWN' && b.dimension === dim) {
        // Convert incoming into bucket unit if possible
        const factor = registry.findFactor(canon, b.unit, ingredientName);
        if (factor !== undefined) {
          b.amount += val * factor;
          merged = true;
          break;
        }
        // Or try converting bucket into incoming unit
        const rev = registry.findFactor(b.unit, canon, ingredientName);
        if (rev !== undefined) {
          b.amount = b.amount * rev + val;
          b.unit = canon;
          merged = true;
          break;
        }
      }
    }
    if (!merged) {
      buckets.push({ unit: canon, dimension: dim, amount: val });
    }
  }

  return buckets
    .map((b) => {
      if (b.dimension === 'VOLUME') {
        const def = unitByName(b.unit);
        if (def?.system === 'IMPERIAL') {
          const toTsp =
            b.unit === 'teaspoon' ? 1 : registry.findFactor(b.unit, 'teaspoon', ingredientName);
          if (toTsp !== undefined) {
            const nice = preferredDisplayUnit('VOLUME', b.amount * toTsp, 'teaspoon');
            return formatQuantity(exact(Math.round(nice.amount * 100) / 100, nice.unit));
          }
        } else if (def?.system === 'METRIC') {
          const toMl =
            b.unit === 'milliliter' ? 1 : registry.findFactor(b.unit, 'milliliter', ingredientName);
          if (toMl !== undefined) {
            const nice = preferredDisplayUnit('VOLUME', b.amount * toMl, 'milliliter');
            return formatQuantity(exact(Math.round(nice.amount * 100) / 100, nice.unit));
          }
        }
      } else if (b.dimension === 'WEIGHT') {
        const def = unitByName(b.unit);
        if (def?.system === 'METRIC') {
          const toG = b.unit === 'gram' ? 1 : registry.findFactor(b.unit, 'gram', ingredientName);
          if (toG !== undefined) {
            const nice = preferredDisplayUnit('WEIGHT', b.amount * toG, 'gram');
            return formatQuantity(exact(Math.round(nice.amount * 100) / 100, nice.unit));
          }
        } else if (def?.system === 'IMPERIAL') {
          const toOz =
            b.unit === 'ounce' ? 1 : registry.findFactor(b.unit, 'ounce', ingredientName);
          if (toOz !== undefined) {
            const nice = preferredDisplayUnit('WEIGHT', b.amount * toOz, 'ounce');
            return formatQuantity(exact(Math.round(nice.amount * 100) / 100, nice.unit));
          }
        }
      }
      return formatQuantity(exact(Math.round(b.amount * 100) / 100, b.unit));
    })
    .join(' + ');
}

function detectBatchPrepHint(
  contributions: readonly OverlayIngredientContribution[],
): string | undefined {
  const byPrep = new Map<string, Set<string>>();
  for (const c of contributions) {
    const prep = c.preparation?.trim().toLowerCase();
    if (!prep) continue;
    const set = byPrep.get(prep) ?? new Set<string>();
    set.add(c.recipeTitle);
    byPrep.set(prep, set);
  }
  for (const [prep, titles] of byPrep) {
    if (titles.size >= 2) {
      return `Prep together (${prep}): ${[...titles].join(' + ')}`;
    }
  }
  return undefined;
}

// ============================================================
// 3. Equipment, Bowls & Vessel Rollup
// ============================================================

interface EquipmentSpec {
  readonly key: string;
  readonly name: string;
  readonly category: EquipmentCategory;
  readonly pattern: RegExp;
  readonly supportsSize?: boolean;
  readonly singleUnitContention?: boolean;
}

const EQUIPMENT_CATALOG: readonly EquipmentSpec[] = [
  {
    key: 'bowl',
    name: 'Mixing bowl',
    category: 'BOWL',
    pattern:
      /\b(?:(\d+|two|three|four)\s+)?(?:(extra[- ]?large|large|medium|small|tiny|heatproof|mixing|serving)\s+)?bowls?\b/gi,
    supportsSize: true,
  },
  {
    key: 'ramekin',
    name: 'Ramekin',
    category: 'BOWL',
    pattern: /\b(?:(\d+|two|three|four|six)\s+)?ramekins?\b/gi,
  },
  {
    key: 'sheet_pan',
    name: 'Baking sheet / sheet pan',
    category: 'BAKEWARE',
    pattern:
      /\b(?:(\d+|two|three)\s+)?(?:(rimmed|large|half|lined|parchment[- ]lined)\s+)?(?:baking\s+sheets?|sheet\s+pans?|cookie\s+sheets?)\b/gi,
    supportsSize: true,
  },
  {
    key: 'baking_dish',
    name: 'Baking dish',
    category: 'BAKEWARE',
    pattern:
      /\b(?:(\d+|two)\s+)?(?:(9\s*[x×]\s*13|8\s*[x×]\s*8|9\s*[x×]\s*9|large|medium|small|shallow|greased)\s+)?(?:baking\s+dish(?:es)?|casserole\s+dish(?:es)?|roasting\s+pans?)\b/gi,
    supportsSize: true,
  },
  {
    key: 'cake_pan',
    name: 'Cake / loaf / muffin pan',
    category: 'BAKEWARE',
    pattern:
      /\b(?:(\d+|two)\s+)?(?:(8-inch|9-inch|springform|bundt|loaf|muffin|tart|pie)\s+)?(?:pans?|tins?|dishes?)\b/gi,
    supportsSize: true,
  },
  {
    key: 'skillet',
    name: 'Skillet / frying pan',
    category: 'COOKWARE',
    pattern:
      /\b(?:(\d+|two)\s+)?(?:(large|medium|small|cast[- ]iron|nonstick|heavy|ovenproof)\s+)?(?:skillets?|frying\s+pans?|saut[eé]\s+pans?)\b/gi,
    supportsSize: true,
  },
  {
    key: 'saucepan',
    name: 'Saucepan',
    category: 'COOKWARE',
    pattern: /\b(?:(\d+|two)\s+)?(?:(large|medium|small|heavy)\s+)?saucepans?\b/gi,
    supportsSize: true,
  },
  {
    key: 'dutch_oven',
    name: 'Dutch oven / large pot',
    category: 'COOKWARE',
    pattern: /\b(?:(large|heavy)\s+)?(?:dutch\s+ovens?|stockpots?|soup\s+pots?)\b/gi,
    singleUnitContention: true,
  },
  {
    key: 'pot',
    name: 'Pot',
    category: 'COOKWARE',
    pattern: /\b(?:(large|medium|small)\s+)?pots?\b/gi,
    supportsSize: true,
  },
  {
    key: 'wok',
    name: 'Wok',
    category: 'COOKWARE',
    pattern: /\bwoks?\b/gi,
    singleUnitContention: true,
  },
  {
    key: 'oven',
    name: 'Oven',
    category: 'APPLIANCE',
    pattern: /\b(?:preheat(?:\s+the)?\s+oven|in\s+the\s+oven|bake\b|roast\b|broil\b)/gi,
    singleUnitContention: true,
  },
  {
    key: 'stand_mixer',
    name: 'Stand / hand mixer',
    category: 'APPLIANCE',
    pattern: /\b(?:stand\s+mixer|hand\s+mixer|electric\s+mixer)\b/gi,
    singleUnitContention: true,
  },
  {
    key: 'food_processor',
    name: 'Food processor',
    category: 'APPLIANCE',
    pattern: /\bfood\s+processor\b/gi,
    singleUnitContention: true,
  },
  {
    key: 'blender',
    name: 'Blender',
    category: 'APPLIANCE',
    pattern: /\b(?:immersion\s+)?blender\b/gi,
    singleUnitContention: true,
  },
  {
    key: 'whisk',
    name: 'Whisk',
    category: 'TOOL',
    pattern: /\bwhisk\b/gi,
  },
  {
    key: 'colander',
    name: 'Colander / strainer',
    category: 'TOOL',
    pattern: /\b(?:colander|fine[- ]mesh\s+strainer|sieve|strainer)\b/gi,
  },
  {
    key: 'thermometer',
    name: 'Instant-read thermometer',
    category: 'TOOL',
    pattern: /\b(?:instant[- ]read\s+)?thermometer\b/gi,
  },
];

const WORD_COUNT_MAP: Readonly<Record<string, number>> = {
  two: 2,
  three: 3,
  four: 4,
  six: 6,
};

function parseExplicitCount(token: string | undefined): number {
  if (!token) return 1;
  const lower = token.toLowerCase();
  if (WORD_COUNT_MAP[lower]) return WORD_COUNT_MAP[lower];
  const n = Number(lower);
  return Number.isFinite(n) && n >= 1 && n <= 12 ? Math.round(n) : 1;
}

function normalizeSizeLabel(raw: string | undefined): string {
  if (!raw) return 'standard';
  const lower = raw.toLowerCase().replace(/\s+/g, ' ').trim();
  if (lower.includes('extra') || lower === 'xl') return 'extra-large';
  if (lower.includes('large')) return 'large';
  if (lower.includes('medium')) return 'medium';
  if (lower.includes('small') || lower.includes('tiny')) return 'small';
  return lower;
}

function extractEquipmentRollup(prepared: readonly PreparedMulticookRecipe[]): {
  equipment: EquipmentRollupItem[];
  totalBowlCount: number;
  conflicts: ResourceConflict[];
} {
  interface RecipeEquipUse {
    sizeCounts: Map<string, number>;
    minCount: number;
  }
  const byKey = new Map<
    string,
    {
      spec: {
        key: string;
        name: string;
        category: EquipmentCategory;
        singleUnitContention?: boolean;
      };
      perRecipe: Map<string, RecipeEquipUse>;
    }
  >();

  function recordUse(
    spec: {
      key: string;
      name: string;
      category: EquipmentCategory;
      singleUnitContention?: boolean;
    },
    recipeId: string,
    size: string,
    count: number,
  ) {
    let entry = byKey.get(spec.key);
    if (!entry) {
      entry = { spec, perRecipe: new Map() };
      byKey.set(spec.key, entry);
    }
    let recUse = entry.perRecipe.get(recipeId);
    if (!recUse) {
      recUse = { sizeCounts: new Map(), minCount: 0 };
      entry.perRecipe.set(recipeId, recUse);
    }
    const prevSizeCount = recUse.sizeCounts.get(size) ?? 0;
    recUse.sizeCounts.set(size, Math.max(prevSizeCount, count));
    // Sum distinct named sizes within a single recipe (e.g. "large bowl" + "small bowl" = 2 bowls for that recipe!)
    const distinctSizeSum = [...recUse.sizeCounts.entries()].reduce((acc, [sz, c]) => {
      // If both "standard" and a named size were seen, only count "standard" if no named size exists
      if (sz === 'standard' && recUse.sizeCounts.size > 1) return acc;
      return acc + c;
    }, 0);
    recUse.minCount = Math.max(recUse.minCount, count, distinctSizeSum);
  }

  for (const { recipe } of prepared) {
    const corpusParts: string[] = [];
    if (recipe.equipment) corpusParts.push(...recipe.equipment);
    for (const step of recipe.instructions) {
      corpusParts.push(step.text);
      for (const ss of step.simplifiedSteps ?? []) corpusParts.push(ss.text);
    }
    const corpus = corpusParts.join('\n');

    for (const spec of EQUIPMENT_CATALOG) {
      spec.pattern.lastIndex = 0;
      let m: RegExpExecArray | null;
      while ((m = spec.pattern.exec(corpus)) !== null) {
        const count = parseExplicitCount(m[1]);
        const size = spec.supportsSize ? normalizeSizeLabel(m[2]) : 'standard';
        recordUse(spec, recipe.id, size, count);
      }
    }

    // Also keep explicit recipe.equipment items that didn't match catalog
    for (const rawItem of recipe.equipment ?? []) {
      const cleaned = rawItem.trim();
      if (!cleaned) continue;
      const matchedCatalog = EQUIPMENT_CATALOG.some((spec) => {
        spec.pattern.lastIndex = 0;
        return spec.pattern.test(cleaned);
      });
      if (!matchedCatalog) {
        const customKey = `custom:${cleaned.toLowerCase()}`;
        recordUse(
          { key: customKey, name: titleCaseFirst(cleaned), category: 'TOOL' },
          recipe.id,
          'standard',
          1,
        );
      }
    }
  }

  const categoryRank: Record<EquipmentCategory, number> = {
    BOWL: 0,
    BAKEWARE: 1,
    COOKWARE: 2,
    APPLIANCE: 3,
    TOOL: 4,
  };

  const equipment: EquipmentRollupItem[] = [];
  let totalBowlCount = 0;
  const conflicts: ResourceConflict[] = [];
  const titleById = new Map(prepared.map((p) => [p.recipe.id, p.recipe.title]));

  for (const { spec, perRecipe } of byKey.values()) {
    const recipeIds = [...perRecipe.keys()];
    const sizeAccum = new Map<string, { count: number; recipeIds: Set<string> }>();
    let recommendedCount = 0;

    for (const [rid, use] of perRecipe) {
      const namedSizes = [...use.sizeCounts.entries()].filter(([sz]) => sz !== 'standard');
      const entries = namedSizes.length > 0 ? namedSizes : [...use.sizeCounts.entries()];
      for (const [sz, c] of entries) {
        const existing = sizeAccum.get(sz) ?? { count: 0, recipeIds: new Set<string>() };
        // For bowls, cookware, and bakeware, concurrent recipes usually need their own vessel.
        // For appliances/tools, a single shared item is used sequentially.
        if (
          spec.category === 'BOWL' ||
          spec.category === 'COOKWARE' ||
          spec.category === 'BAKEWARE'
        ) {
          existing.count += c;
        } else {
          existing.count = Math.max(existing.count, c);
        }
        existing.recipeIds.add(rid);
        sizeAccum.set(sz, existing);
      }
      if (
        spec.category === 'BOWL' ||
        spec.category === 'COOKWARE' ||
        spec.category === 'BAKEWARE'
      ) {
        recommendedCount += Math.max(1, use.minCount);
      } else {
        recommendedCount = Math.max(recommendedCount, use.minCount, 1);
      }
    }

    const sizeBreakdown: EquipmentSizeBreakdown[] = [...sizeAccum.entries()]
      .filter(([sz]) => sz !== 'standard')
      .map(([size, v]) => ({
        size,
        count: v.count,
        recipeIds: [...v.recipeIds],
      }))
      .sort((a, b) => b.count - a.count || a.size.localeCompare(b.size));

    if (spec.key === 'bowl') {
      totalBowlCount += recommendedCount;
    }

    const notes =
      spec.key === 'bowl' && recommendedCount > 1
        ? `Pull out ${recommendedCount} bowls upfront${
            sizeBreakdown.length > 0
              ? ` (${sizeBreakdown.map((s) => `${s.count} ${s.size}`).join(', ')})`
              : ''
          }`
        : undefined;

    equipment.push({
      key: spec.key,
      name: spec.name,
      category: spec.category,
      recommendedCount,
      sizeBreakdown,
      recipeIds,
      isShared: recipeIds.length > 1,
      ...(notes ? { notes } : {}),
    });

    if (spec.singleUnitContention && spec.key !== 'oven' && recipeIds.length > 1) {
      conflicts.push({
        id: `appliance:${spec.key}`,
        kind: 'SHARED_APPLIANCE',
        severity: 'WARNING',
        title: `Shared ${spec.name.toLowerCase()}`,
        detail: `${recipeIds.map((id) => titleById.get(id) ?? 'Recipe').join(' and ')} both use a ${spec.name.toLowerCase()}. Plan to sequence or wash between uses.`,
        recipeIds,
      });
    }
  }

  equipment.sort(
    (a, b) =>
      categoryRank[a.category] - categoryRank[b.category] ||
      Number(b.isShared) - Number(a.isShared) ||
      a.name.localeCompare(b.name),
  );

  // Oven temperature coordination across recipes
  const ovenTempsByRecipe = new Map<string, number[]>();
  for (const { recipe } of prepared) {
    const temps = new Set<number>();
    for (const step of recipe.instructions) {
      const t = extractStepTemperature(step);
      if (!t) continue;
      const f = toFahrenheit(t);
      // Filter to plausible oven temps (200°F - 550°F)
      if (f >= 200 && f <= 550) {
        temps.add(f);
      }
    }
    if (temps.size > 0) {
      ovenTempsByRecipe.set(
        recipe.id,
        [...temps].sort((a, b) => a - b),
      );
    }
  }

  if (ovenTempsByRecipe.size >= 2) {
    const allPrimaryTemps = [...ovenTempsByRecipe.entries()]
      .map(([rid, ts]) => {
        const primary = ts[0];
        if (primary === undefined) return undefined;
        return {
          rid,
          title: titleById.get(rid) ?? 'Recipe',
          tempF: primary,
        };
      })
      .filter((x): x is { rid: string; title: string; tempF: number } => x !== undefined);
    const distinctTemps = [...new Set(allPrimaryTemps.map((x) => x.tempF))].sort((a, b) => a - b);
    const rids = allPrimaryTemps.map((x) => x.rid);
    const lowest = distinctTemps[0];
    const highest = distinctTemps[distinctTemps.length - 1];
    if (distinctTemps.length === 1 && lowest !== undefined) {
      conflicts.unshift({
        id: 'oven:match',
        kind: 'OVEN_MATCH',
        severity: 'INFO',
        title: `Shared oven at ${lowest}°F`,
        detail: `${allPrimaryTemps.map((x) => x.title).join(' and ')} both bake at ${lowest}°F — they can share the oven.`,
        recipeIds: rids,
        temperaturesF: distinctTemps,
      });
    } else if (lowest !== undefined && highest !== undefined) {
      const spread = highest - lowest;
      conflicts.unshift({
        id: 'oven:conflict',
        kind: 'OVEN_TEMP_CONFLICT',
        severity: 'WARNING',
        title: `Oven temperature conflict (${distinctTemps.map((t) => `${t}°F`).join(' vs ')})`,
        detail: `${allPrimaryTemps.map((x) => `${x.title}: ${x.tempF}°F`).join(' · ')}. ${
          spread <= 25
            ? 'Within 25°F — you can likely split the difference and check early.'
            : 'Start the higher-temp or longer dish first, or plan to bake sequentially.'
        }`,
        recipeIds: rids,
        temperaturesF: distinctTemps,
      });
    }
  }

  return { equipment, totalBowlCount, conflicts };
}

// ============================================================
// 4. Deterministic Phase-Interleaved Step Timeline
// ============================================================

const PREHEAT_PREP_RE =
  /\b(preheat|grease|line\s+(?:a|the)|parchment|chop|dice|mince|slice|grate|shred|peel|trim|whisk|mix\s+together|combine\s+(?:the\s+)?dry|sift|measure|wash|rinse|pat\s+dry|season|marinate|soak|bring\s+to\s+room)\b/i;

const FINISH_SERVE_RE =
  /\b(garnish|serve|plate|sprinkle\s+(?:with|on\s+top)|drizzle|slice\s+and\s+serve|let\s+(?:it\s+)?rest|cool\s+completely|cool\s+on\s+a\s+wire|transfer\s+to\s+(?:a\s+)?serving|top\s+with|enjoy)\b/i;

const LONG_PASSIVE_RE =
  /\b(bake|roast|simmer|braise|slow\s+cook|chill|refrigerate|freeze|rise|proof|steep|marinate|rest)\b/i;

function classifyStepPhase(
  step: Instruction,
  stepIdx: number,
  totalSteps: number,
  maxDurationSec: number,
): MulticookPhase {
  const text = step.text;
  if (stepIdx === 0 && /\bpreheat\b/i.test(text)) {
    return 'PREHEAT_AND_PREP';
  }
  if (stepIdx === totalSteps - 1 && FINISH_SERVE_RE.test(text) && maxDurationSec < 15 * 60) {
    return 'FINISH_AND_SERVE';
  }
  if (maxDurationSec >= 15 * 60 && LONG_PASSIVE_RE.test(text)) {
    return 'LONG_COOK';
  }
  if (
    stepIdx <= Math.floor(totalSteps / 3) &&
    PREHEAT_PREP_RE.test(text) &&
    maxDurationSec < 15 * 60
  ) {
    return 'PREHEAT_AND_PREP';
  }
  if (maxDurationSec >= 20 * 60) {
    return 'LONG_COOK';
  }
  if (stepIdx === totalSteps - 1 && totalSteps > 2 && maxDurationSec <= 5 * 60) {
    return 'FINISH_AND_SERVE';
  }
  return 'ACTIVE_COOK';
}

const PHASE_ORDER: Record<MulticookPhase, number> = {
  PREHEAT_AND_PREP: 0,
  LONG_COOK: 1,
  ACTIVE_COOK: 2,
  FINISH_AND_SERVE: 3,
};

// ============================================================
// 5. Fingerprint & Main Entry Point
// ============================================================

function canonicalNum(n: number): string {
  const rounded = Math.round(n * 10000) / 10000;
  const normalized = Object.is(rounded, -0) ? 0 : rounded;
  const fixed = normalized.toFixed(4).replace(/\.?0+$/, '');
  return fixed === '' || fixed === '-0' ? '0' : fixed;
}

function canonicalIngredientQuantity(ing: Ingredient): string {
  if (!isMeasured(ing)) {
    return `V:${(ing.description ?? '').trim()}`;
  }
  const q = ing.quantity;
  switch (q.type) {
    case 'EXACT':
      return `E:${canonicalNum(q.amount)}:${q.unit.trim()}`;
    case 'FRACTIONAL':
      return `F:${q.whole}:${q.numerator}/${q.denominator}:${q.unit.trim()}`;
    case 'RANGE':
      return `R:${canonicalNum(q.min)}-${canonicalNum(q.max)}:${q.unit.trim()}`;
  }
}

function fnv1a64Hex(input: string): string {
  const bytes = new TextEncoder().encode(input);
  let hash = 0xcbf29ce484222325n;
  const prime = 0x100000001b3n;
  const mask = 0xffffffffffffffffn;
  for (const b of bytes) {
    hash ^= BigInt(b);
    hash = (hash * prime) & mask;
  }
  return hash.toString(16).padStart(16, '0');
}

export function multicookPlanFingerprint(
  entries: readonly MulticookRecipeEntry[],
  recipesById: ReadonlyMap<string, Recipe>,
): string {
  const canonical = entries
    .map((e) => {
      const r = recipesById.get(e.recipeId);
      const header = `${e.recipeId}@${canonicalNum(e.scaleFactor)}:${e.unitSystem ?? ''}`;
      if (!r) return `${header}:MISSING`;
      const equip = (r.equipment ?? []).map((s) => s.trim()).join(',');
      const ings = r.ingredients
        .map(
          (ing) =>
            `${ing.name.trim()}|${canonicalIngredientQuantity(ing)}|${(ing.preparation ?? '').trim()}|${(ing.notes ?? '').trim()}`,
        )
        .join(';');
      const steps = r.instructions
        .map((s) => {
          const temp = s.temperature
            ? `${canonicalNum(s.temperature.value)}${s.temperature.unit}`
            : '';
          return `${s.stepNumber}|${s.text.trim()}|${temp}|${(s.notes ?? '').trim()}`;
        })
        .join(';');
      return `${header}|${r.title.trim()}|${(r.timeEstimate ?? '').trim()}|${equip}|I:${ings}|S:${steps}`;
    })
    .join('\n---\n');
  return `v2:${fnv1a64Hex(canonical)}`;
}

function convertQuantityToSystem(
  q: Quantity,
  targetSystem: UnitSystem,
  ingredientName: string,
  registry: ConversionRegistry,
): Quantity {
  const canon = canonicalUnitName(getUnit(q));
  const def = unitByName(canon) ?? findUnit(canon);
  if (!def || def.system === targetSystem) return q;
  let targetUnit: string;
  if (def.dimension === 'VOLUME') {
    targetUnit = targetSystem === 'METRIC' ? 'milliliter' : 'cup';
  } else if (def.dimension === 'WEIGHT') {
    targetUnit = targetSystem === 'METRIC' ? 'gram' : 'ounce';
  } else {
    return q;
  }
  const factor = registry.findFactor(canon, targetUnit, ingredientName);
  if (factor === undefined) return q;
  const val = Math.round(quantityToNumber(q) * factor * 100) / 100;
  return exact(val, targetUnit);
}

function prepareRecipe(
  recipe: Recipe,
  entry: MulticookRecipeEntry,
  registry: ConversionRegistry,
): Recipe {
  const factor =
    Number.isFinite(entry.scaleFactor) && entry.scaleFactor > 0 ? entry.scaleFactor : 1;
  if (factor === 1 && !entry.unitSystem) return recipe;

  const ingredients = recipe.ingredients.map((ing): Ingredient => {
    if (!isMeasured(ing)) return ing;
    let q = factor !== 1 ? scaleQuantity(ing.quantity, factor) : ing.quantity;
    if (entry.unitSystem) {
      q = convertQuantityToSystem(q, entry.unitSystem, ing.name, registry);
    }
    return measured({
      id: ing.id,
      name: ing.name,
      quantity: q,
      preparation: ing.preparation,
      notes: ing.notes,
      linkedRecipeId: ing.linkedRecipeId,
      linkSource: ing.linkSource,
    });
  });

  const servings =
    recipe.servings && factor !== 1
      ? {
          amount: recipe.servings.amount * factor,
          description: recipe.servings.description,
          ...(recipe.servings.amountMax !== undefined
            ? { amountMax: recipe.servings.amountMax * factor }
            : {}),
        }
      : recipe.servings;

  return { ...recipe, ingredients, servings };
}

export function buildMulticookOverlay(
  entries: readonly MulticookRecipeEntry[],
  recipesById: ReadonlyMap<string, Recipe>,
  registry: ConversionRegistry = createRegistry(),
): MulticookOverlayResult {
  const preparedRecipes: PreparedMulticookRecipe[] = [];
  for (const entry of entries) {
    const raw = recipesById.get(entry.recipeId);
    if (!raw) continue;
    preparedRecipes.push({
      entry,
      recipe: prepareRecipe(raw, entry, registry),
    });
  }

  // 1. Consolidate ingredients across all recipes
  interface GroupAccum {
    key: string;
    displayName: string;
    measuredQuantities: Quantity[];
    hasVague: boolean;
    recipeIds: Set<string>;
    contributions: OverlayIngredientContribution[];
  }
  const groupsByKey = new Map<string, GroupAccum>();
  const ingredientKeyByPair = new Map<string, string>(); // `${recipeId}:${ingredientId}` -> key

  for (const { entry, recipe } of preparedRecipes) {
    for (const ing of recipe.ingredients) {
      const key = canonicalIngredientKey(ing.name);
      ingredientKeyByPair.set(`${recipe.id}:${ing.id}`, key);
      let acc = groupsByKey.get(key);
      if (!acc) {
        acc = {
          key,
          displayName: titleCaseFirst(key || ing.name),
          measuredQuantities: [],
          hasVague: false,
          recipeIds: new Set(),
          contributions: [],
        };
        groupsByKey.set(key, acc);
      }
      acc.recipeIds.add(recipe.id);
      let qtyText = 'as needed';
      if (isMeasured(ing)) {
        acc.measuredQuantities.push(ing.quantity);
        qtyText = formatQuantity(ing.quantity);
      } else {
        acc.hasVague = true;
        if (ing.description?.trim()) qtyText = ing.description.trim();
      }
      acc.contributions.push({
        recipeId: recipe.id,
        recipeTitle: recipe.title,
        colorIndex: entry.colorIndex,
        ingredientId: ing.id,
        originalName: ing.name,
        quantityText: qtyText,
        ...(ing.preparation ? { preparation: ing.preparation } : {}),
        ...(ing.notes ? { notes: ing.notes } : {}),
      });
    }
  }

  const ingredients: OverlayIngredientGroup[] = [...groupsByKey.values()]
    .map((acc) => {
      const recipeIds = [...acc.recipeIds];
      const uniqueOriginalNames = [
        ...new Set(acc.contributions.map((c) => c.originalName.trim().toLowerCase())),
      ];
      const preferredName =
        uniqueOriginalNames.length === 1 && acc.contributions[0]
          ? acc.contributions[0].originalName.trim()
          : acc.displayName;
      const combinedQuantityText =
        acc.measuredQuantities.length > 0
          ? combineQuantities(acc.measuredQuantities, preferredName, registry) +
            (acc.hasVague ? ' (+ as needed)' : '')
          : 'as needed';
      const batchPrepHint =
        recipeIds.length > 1 ? detectBatchPrepHint(acc.contributions) : undefined;
      return {
        key: acc.key,
        displayName: preferredName,
        combinedQuantityText,
        isShared: recipeIds.length > 1,
        recipeIds,
        contributions: acc.contributions,
        ...(batchPrepHint ? { batchPrepHint } : {}),
      };
    })
    .sort((a, b) => {
      if (a.isShared !== b.isShared) return a.isShared ? -1 : 1;
      if (b.recipeIds.length !== a.recipeIds.length) return b.recipeIds.length - a.recipeIds.length;
      return a.displayName.localeCompare(b.displayName);
    });

  const sharedGroupMap = new Map<string, OverlayIngredientGroup>(
    ingredients.map((g) => [g.key, g]),
  );
  const titleById = new Map(preparedRecipes.map((p) => [p.recipe.id, p.recipe.title]));

  // 2. Equipment & resource rollup
  const { equipment, totalBowlCount, conflicts } = extractEquipmentRollup(preparedRecipes);

  // 3. Linked sub-recipe suggestions
  const selectedIds = new Set(entries.map((e) => e.recipeId));
  const seenLinked = new Set<string>();
  const linkedSuggestions: LinkedSubRecipeSuggestion[] = [];
  for (const { recipe } of preparedRecipes) {
    for (const ing of recipe.ingredients) {
      if (
        ing.linkedRecipeId &&
        !selectedIds.has(ing.linkedRecipeId) &&
        !seenLinked.has(ing.linkedRecipeId)
      ) {
        seenLinked.add(ing.linkedRecipeId);
        linkedSuggestions.push({
          sourceRecipeId: recipe.id,
          sourceRecipeTitle: recipe.title,
          ingredientName: ing.name,
          linkedRecipeId: ing.linkedRecipeId,
        });
      }
    }
  }

  // 4. Build overlaid step timeline using dependency-preserving frontier scheduling.
  // Each recipe's steps remain strictly in topological (stepNumber) order while
  // interleaving across recipes by phase, preheat priority, passive duration, and
  // remaining recipe duration.
  interface RecipeStepNode {
    step: Omit<OverlayStep, 'suggestedStartMinutes'>;
    remainingDurationSec: number;
    recipeOrder: number;
  }

  const recipeQueues: RecipeStepNode[][] = [];
  preparedRecipes.forEach(({ entry, recipe }, recipeOrder) => {
    const ingById = new Map<string, Ingredient>(recipe.ingredients.map((i) => [i.id, i]));
    const total = recipe.instructions.length;
    const baseSteps: Omit<OverlayStep, 'suggestedStartMinutes'>[] = recipe.instructions.map(
      (step, idx) => {
        const durations = durationsForInstruction(step);
        const maxDur = durations.reduce((m, d) => Math.max(m, d.seconds), 0);
        const estimatedDurationSec = maxDur > 0 ? maxDur : 180;
        const phase = classifyStepPhase(step, idx, total, maxDur);
        const temperature = extractStepTemperature(step);

        const ingredientRefs: OverlayStepIngredientRef[] = [];
        for (const ref of step.ingredientRefs) {
          const ing = ingById.get(ref.ingredientId);
          if (!ing) continue;
          const sharedKey =
            ingredientKeyByPair.get(`${recipe.id}:${ing.id}`) ?? canonicalIngredientKey(ing.name);
          const group = sharedGroupMap.get(sharedKey);
          const otherRecipeTitles = (group?.recipeIds ?? [])
            .filter((id) => id !== recipe.id)
            .map((id) => titleById.get(id) ?? 'Other recipe');
          const effectiveQty = ref.quantity
            ? entry.scaleFactor !== 1
              ? scaleQuantity(ref.quantity, entry.scaleFactor)
              : ref.quantity
            : isMeasured(ing)
              ? ing.quantity
              : undefined;
          ingredientRefs.push({
            ingredientId: ing.id,
            name: ing.name,
            ...(effectiveQty ? { quantityText: formatQuantity(effectiveQty) } : {}),
            sharedKey,
            isShared: otherRecipeTitles.length > 0,
            otherRecipeTitles,
          });
        }

        return {
          id: `${recipe.id}:${step.id}`,
          recipeId: recipe.id,
          recipeTitle: recipe.title,
          colorIndex: entry.colorIndex,
          stepNumber: step.stepNumber,
          totalStepsInRecipe: total,
          phase,
          text: step.text,
          ...(step.simplifiedSteps ? { simplifiedSteps: step.simplifiedSteps } : {}),
          ...(step.subInstructions ? { subInstructions: step.subInstructions } : {}),
          ...(step.notes ? { notes: step.notes } : {}),
          ...(temperature ? { temperature } : {}),
          durations,
          estimatedDurationSec,
          ingredientRefs,
        };
      },
    );

    // Precompute suffix remaining duration from each step through the end of the recipe
    const suffixDurs = new Array<number>(baseSteps.length).fill(0);
    let running = 0;
    for (let i = baseSteps.length - 1; i >= 0; i--) {
      running += baseSteps[i]!.estimatedDurationSec;
      suffixDurs[i] = running;
    }

    recipeQueues.push(
      baseSteps.map((step, i) => ({
        step,
        remainingDurationSec: suffixDurs[i] ?? step.estimatedDurationSec,
        recipeOrder,
      })),
    );
  });

  function compareFrontierNodes(a: RecipeStepNode, b: RecipeStepNode): number {
    const pa = PHASE_ORDER[a.step.phase];
    const pb = PHASE_ORDER[b.step.phase];
    if (pa !== pb) return pa - pb;
    if (a.step.phase === 'PREHEAT_AND_PREP') {
      const aPre = /\bpreheat\b/i.test(a.step.text) ? 0 : 1;
      const bPre = /\bpreheat\b/i.test(b.step.text) ? 0 : 1;
      if (aPre !== bPre) return aPre - bPre;
    }
    if (
      a.step.phase === 'LONG_COOK' &&
      b.step.estimatedDurationSec !== a.step.estimatedDurationSec
    ) {
      return b.step.estimatedDurationSec - a.step.estimatedDurationSec;
    }
    if (b.remainingDurationSec !== a.remainingDurationSec) {
      return b.remainingDurationSec - a.remainingDurationSec;
    }
    return a.recipeOrder - b.recipeOrder;
  }

  const cursors = new Array<number>(recipeQueues.length).fill(0);
  const scheduledSteps: Omit<OverlayStep, 'suggestedStartMinutes'>[] = [];

  for (;;) {
    let bestQueueIdx = -1;
    let bestNode: RecipeStepNode | undefined;
    for (let q = 0; q < recipeQueues.length; q++) {
      const queue = recipeQueues[q]!;
      const idx = cursors[q]!;
      if (idx >= queue.length) continue;
      const candidate = queue[idx]!;
      if (!bestNode || compareFrontierNodes(candidate, bestNode) < 0) {
        bestNode = candidate;
        bestQueueIdx = q;
      }
    }
    if (bestQueueIdx === -1 || !bestNode) break;
    scheduledSteps.push(bestNode.step);
    cursors[bestQueueIdx] = (cursors[bestQueueIdx] ?? 0) + 1;
  }

  // Estimate cumulative clock offsets (passive LONG_COOK steps run in parallel once started).
  let cursorSec = 0;
  let longestParallelEndSec = 0;
  const timeline: OverlayStep[] = scheduledSteps.map((step) => {
    const suggestedStartMinutes = Math.round(cursorSec / 60);
    if (step.phase === 'LONG_COOK') {
      longestParallelEndSec = Math.max(
        longestParallelEndSec,
        cursorSec + step.estimatedDurationSec,
      );
      cursorSec += 120; // ~2 min hands-on to get dish into oven / on burner
    } else {
      cursorSec += Math.min(step.estimatedDurationSec, 10 * 60);
    }
    return { ...step, suggestedStartMinutes };
  });

  const totalEstimatedMinutes = Math.max(
    1,
    Math.round(Math.max(cursorSec, longestParallelEndSec) / 60),
  );

  return {
    preparedRecipes,
    ingredients,
    sharedIngredientCount: ingredients.filter((i) => i.isShared).length,
    equipment,
    totalBowlCount,
    conflicts,
    timeline,
    totalEstimatedMinutes,
    linkedSuggestions,
    fingerprint: multicookPlanFingerprint(entries, recipesById),
  };
}

export function buildMulticookAIPayload(
  session: MulticookSession,
  overlay: MulticookOverlayResult,
): Record<string, unknown> {
  return {
    title: session.title,
    targetServeTime: session.targetServeTime ?? null,
    notes: session.notes ?? null,
    sharedIngredientsSummary: overlay.ingredients
      .filter((i) => i.isShared)
      .map((i) => ({
        name: i.displayName,
        combinedQuantity: i.combinedQuantityText,
        contributions: i.contributions.map((c) => ({
          recipeId: c.recipeId,
          recipeTitle: c.recipeTitle,
          quantity: c.quantityText,
          preparation: c.preparation ?? null,
        })),
      })),
    detectedEquipment: overlay.equipment.map((e) => ({
      name: e.name,
      category: e.category,
      recommendedCount: e.recommendedCount,
      sizes: e.sizeBreakdown,
      recipeIds: e.recipeIds,
    })),
    detectedConflicts: overlay.conflicts.map((c) => ({
      kind: c.kind,
      title: c.title,
      detail: c.detail,
    })),
    recipes: overlay.preparedRecipes.map(({ entry, recipe }) => ({
      id: recipe.id,
      title: recipe.title,
      scaleFactor: entry.scaleFactor,
      timeEstimate: recipe.timeEstimate ?? null,
      equipment: recipe.equipment ?? [],
      ingredients: recipe.ingredients.map((ing) => ({
        name: ing.name,
        quantity: isMeasured(ing) ? formatQuantity(ing.quantity) : (ing.description ?? 'as needed'),
        preparation: ing.preparation ?? null,
      })),
      instructions: recipe.instructions.map((s) => ({
        stepNumber: s.stepNumber,
        text: s.text,
        temperature: s.temperature ?? null,
        notes: s.notes ?? null,
      })),
    })),
  };
}
